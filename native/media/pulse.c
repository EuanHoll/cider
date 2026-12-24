// The part of PulseAudio's client library that Darling's CoreAudio uses, without a PulseAudio: one output, which is
// whatever Windows plays sound on (src/sound.cpp), and no microphone. Darling runs all of it on one serial queue, so
// nothing is locked here.
#include <pulse/pulseaudio.h>
#include <elfcalls.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "media.h"
extern const struct elf_calls *_elfcalls;
static uint64_t (*sound_call)(uint32_t what, uint64_t argument);
#define NAME "windows"

struct pa_context {
    int refs;
    pa_context_state_t state;
    pa_mainloop_api *api;
    pa_context_notify_cb_t changed;
    void *data;
};

struct pa_operation {
    int refs, stopped;
    pa_context *context;
    pa_stream *stream;
    void (*run)(pa_operation *);
    void *callback, *data;
};

struct pa_stream {
    int refs;
    pa_context *context;
    pa_stream_state_t state;
    pa_sample_spec spec;
    pa_buffer_attr attr;
    uint64_t id;
    int fd;
    pa_io_event *event;
    void *buffer;
    size_t size;
    pa_stream_request_cb_t write;
    void *write_data;
    pa_stream_notify_cb_t changed;
    void *changed_data;
};

// ---- answers come later, from the main loop, as a server's would ----
static void operation_free(pa_operation *o) {
    if (--o->refs) return;
    if (o->context) pa_context_unref(o->context);
    if (o->stream) pa_stream_unref(o->stream);
    free(o);
}

static void fire(pa_mainloop_api *a, pa_defer_event *e, void *data) {
    pa_operation *o = data;
    a->defer_free(e);
    if (!o->stopped) {
        o->run(o);
        o->stopped = 1;
    }
    operation_free(o);
}

static pa_operation *later(pa_context *c, pa_stream *s, void (*run)(pa_operation *), void *callback, void *data) {
    pa_operation *o = calloc(1, sizeof *o);
    o->refs = 2;
    o->context = pa_context_ref(c);
    o->stream = s ? pa_stream_ref(s) : 0;
    o->run = run;
    o->callback = callback;
    o->data = data;
    c->api->defer_new(c->api, fire, o);
    return o;
}

void pa_operation_unref(pa_operation *o) { operation_free(o); }

void pa_operation_cancel(pa_operation *o) { o->stopped = 1; }

// ---- the connection ----
pa_context *pa_context_new_with_proplist(pa_mainloop_api *api, const char *name, const pa_proplist *p) {
    pa_context *c = calloc(1, sizeof *c);
    c->refs = 1;
    c->api = api;
    return c;
}

pa_context *pa_context_ref(pa_context *c) {
    c->refs++;
    return c;
}

void pa_context_unref(pa_context *c) {
    if (!--c->refs) free(c);
}

pa_context_state_t pa_context_get_state(const pa_context *c) { return c->state; }

void pa_context_set_state_callback(pa_context *c, pa_context_notify_cb_t cb, void *data) {
    c->changed = cb;
    c->data = data;
}

static void connected(pa_operation *o) {
    pa_context *c = o->context;
    if (c->state != PA_CONTEXT_CONNECTING) return;
    c->state = PA_CONTEXT_READY;
    if (c->changed) c->changed(c, c->data);
}

int pa_context_connect(pa_context *c, const char *server, pa_context_flags_t flags, const pa_spawn_api *api) {
    void *lib = _elfcalls ? _elfcalls->dlopen("cider-sound") : 0;
    if (lib) sound_call = _elfcalls->dlsym(lib, "sound_call");
    if (!sound_call) {
        c->state = PA_CONTEXT_FAILED;
        return -1;
    }
    c->state = PA_CONTEXT_CONNECTING;
    pa_operation_unref(later(c, 0, connected, 0, 0));
    return 0;
}

void pa_context_disconnect(pa_context *c) {
    c->state = PA_CONTEXT_TERMINATED;
    if (c->changed) c->changed(c, c->data);
}

// ---- the one output ----
static void about_server(pa_operation *o) {
    pa_server_info i = {
        .server_name = "cider", .default_sink_name = NAME, .sample_spec = {PA_SAMPLE_FLOAT32LE, 48000, 2}};
    pa_channel_map_init_stereo(&i.channel_map);
    ((pa_server_info_cb_t)o->callback)(o->context, &i, o->data);
}

pa_operation *pa_context_get_server_info(pa_context *c, pa_server_info_cb_t cb, void *data) {
    return later(c, 0, about_server, cb, data);
}

static void about_sink(pa_operation *o) {
    pa_sink_info i = {.name = NAME,
                      .description = "Windows",
                      .driver = "cider",
                      .card = PA_INVALID_INDEX,
                      .owner_module = PA_INVALID_INDEX,
                      .monitor_source = PA_INVALID_INDEX,
                      .sample_spec = {PA_SAMPLE_FLOAT32LE, 48000, 2},
                      .state = PA_SINK_RUNNING,
                      .base_volume = PA_VOLUME_NORM,
                      .n_volume_steps = PA_VOLUME_NORM + 1,
                      .latency = 20000,
                      .configured_latency = 20000};
    pa_channel_map_init_stereo(&i.channel_map);
    pa_cvolume_set(&i.volume, 2, PA_VOLUME_NORM);
    i.proplist = pa_proplist_new();
    ((pa_sink_info_cb_t)o->callback)(o->context, &i, 0, o->data);
    pa_proplist_free(i.proplist);
    ((pa_sink_info_cb_t)o->callback)(o->context, 0, 1, o->data);
}

static void no_sink(pa_operation *o) { ((pa_sink_info_cb_t)o->callback)(o->context, 0, -1, o->data); }

static void no_source(pa_operation *o) { ((pa_source_info_cb_t)o->callback)(o->context, 0, -1, o->data); }

static void end_of_sources(pa_operation *o) { ((pa_source_info_cb_t)o->callback)(o->context, 0, 1, o->data); }

pa_operation *pa_context_get_sink_info_list(pa_context *c, pa_sink_info_cb_t cb, void *data) {
    return later(c, 0, about_sink, cb, data);
}

pa_operation *pa_context_get_sink_info_by_name(pa_context *c, const char *name, pa_sink_info_cb_t cb, void *data) {
    return later(c, 0, !name || name[0] == '@' || !strcmp(name, NAME) ? about_sink : no_sink, cb, data);
}

pa_operation *pa_context_get_source_info_list(pa_context *c, pa_source_info_cb_t cb, void *data) {
    return later(c, 0, end_of_sources, cb, data);
}

pa_operation *pa_context_get_source_info_by_name(pa_context *c, const char *name, pa_source_info_cb_t cb, void *data) {
    return later(c, 0, no_source, cb, data);
}

static void yes(pa_operation *o) {
    if (o->callback) ((pa_context_success_cb_t)o->callback)(o->context, 1, o->data);
}

static void no(pa_operation *o) {
    if (o->callback) ((pa_context_success_cb_t)o->callback)(o->context, 0, o->data);
}

pa_operation *pa_context_subscribe(pa_context *c, pa_subscription_mask_t m, pa_context_success_cb_t cb, void *data) {
    return later(c, 0, yes, cb, data);
}

void pa_context_set_subscribe_callback(pa_context *c, pa_context_subscribe_cb_t cb, void *data) {}

// The computer's volume is the user's: nothing here changes it.
#define SETTER(name, ...) \
    pa_operation *name(pa_context *c, const char *n, ##__VA_ARGS__, pa_context_success_cb_t cb, void *data)

SETTER(pa_context_set_default_sink)
{ return later(c, 0, yes, cb, data); }

SETTER(pa_context_set_default_source)
{ return later(c, 0, no, cb, data); }

SETTER(pa_context_set_sink_mute_by_name, int on)
{ return later(c, 0, no, cb, data); }

SETTER(pa_context_set_source_mute_by_name, int on)
{ return later(c, 0, no, cb, data); }

SETTER(pa_context_set_sink_port_by_name, const char *port)
{ return later(c, 0, no, cb, data); }

SETTER(pa_context_set_source_port_by_name, const char *port)
{ return later(c, 0, no, cb, data); }

SETTER(pa_context_set_sink_volume_by_name, const pa_cvolume *v)
{ return later(c, 0, no, cb, data); }

SETTER(pa_context_set_source_volume_by_name, const pa_cvolume *v)
{ return later(c, 0, no, cb, data); }

// ---- streams ----
static void change(pa_stream *s, pa_stream_state_t state) {
    pa_stream_ref(s);
    s->state = state;
    if (s->changed) s->changed(s, s->changed_data);
    pa_stream_unref(s);
}

static void fd_unused(pa_mainloop_api *a, pa_io_event *e, void *fd) { close((int)(intptr_t)fd); }

static void shut(pa_stream *s) {
    if (s->event) {
        pa_mainloop_api *a = s->context->api;
        a->io_set_destroy(s->event, fd_unused);
        a->io_free(s->event);
        s->event = 0;
    } else if (s->id && s->fd >= 0) {
        close(s->fd);
    }
    if (s->id) sound_call(SOUND_CLOSE, s->id);
    s->id = 0;
    s->fd = -1;
}

pa_stream *pa_stream_new(pa_context *c, const char *name, const pa_sample_spec *spec, const pa_channel_map *map) {
    if (!pa_sample_spec_valid(spec)) return 0;
    pa_stream *s = calloc(1, sizeof *s);
    s->refs = 1;
    s->context = pa_context_ref(c);
    s->spec = *spec;
    s->fd = -1;
    return s;
}

pa_stream *pa_stream_ref(pa_stream *s) {
    s->refs++;
    return s;
}

void pa_stream_unref(pa_stream *s) {
    if (--s->refs) return;
    shut(s);
    free(s->buffer);
    pa_context_unref(s->context);
    free(s);
}

pa_stream_state_t pa_stream_get_state(const pa_stream *s) { return s->state; }

void pa_stream_set_state_callback(pa_stream *s, pa_stream_notify_cb_t cb, void *data) {
    s->changed = cb;
    s->changed_data = data;
}

void pa_stream_set_write_callback(pa_stream *s, pa_stream_request_cb_t cb, void *data) {
    s->write = cb;
    s->write_data = data;
}

void pa_stream_set_read_callback(pa_stream *s, pa_stream_request_cb_t cb, void *data) {}

static void room(pa_mainloop_api *a, pa_io_event *e, int fd, pa_io_event_flags_t f, void *data) {
    pa_stream *s = pa_stream_ref(data);
    size_t n = s->id ? sound_call(SOUND_ROOM, s->id) : 0;
    if (n >= s->attr.minreq && s->write) s->write(s, n, s->write_data);
    pa_stream_unref(s);
}

static void opened(pa_operation *o) {
    pa_stream *s = o->stream;
    if (s->state != PA_STREAM_CREATING) return;
    change(s, PA_STREAM_READY);
    if (s->state != PA_STREAM_READY || !s->id) return;
    s->event = s->context->api->io_new(s->context->api, s->fd, PA_IO_EVENT_INPUT, room, s);
    sound_call(SOUND_PLAY, s->id);
}

int pa_stream_connect_playback(pa_stream *s, const char *device, const pa_buffer_attr *a, pa_stream_flags_t flags,
                               const pa_cvolume *v, pa_stream *with) {
    size_t frame = pa_frame_size(&s->spec), second = frame * s->spec.rate;
    s->attr = a ? *a : (pa_buffer_attr){-1, -1, -1, -1, -1};
    if (s->attr.tlength == (uint32_t)-1) s->attr.tlength = second / 10 / frame * frame;
    if (s->attr.minreq == (uint32_t)-1) s->attr.minreq = s->attr.tlength / 4 / frame * frame;
    s->attr.prebuf = s->attr.tlength;
    if (s->attr.maxlength == (uint32_t)-1) s->attr.maxlength = 2 * s->attr.tlength;
    struct sound_open o = {s->spec.format, s->spec.rate, s->spec.channels, s->attr.tlength, s->attr.minreq, -1};
    s->id = sound_call(SOUND_OPEN, (uint64_t)&o);
    s->fd = o.fd;
    if (!s->id) {
        s->state = PA_STREAM_FAILED;
        return -1;
    }
    s->state = PA_STREAM_CREATING;
    pa_operation_unref(later(s->context, s, opened, 0, 0));
    return 0;
}

int pa_stream_connect_record(pa_stream *s, const char *device, const pa_buffer_attr *a, pa_stream_flags_t flags) {
    s->state = PA_STREAM_FAILED;
    return -1;
}

int pa_stream_disconnect(pa_stream *s) {
    if (s->state == PA_STREAM_UNCONNECTED || s->state >= PA_STREAM_FAILED) return -1;
    shut(s);
    change(s, PA_STREAM_TERMINATED);
    return 0;
}

size_t pa_stream_writable_size(const pa_stream *s) { return s->id ? sound_call(SOUND_ROOM, s->id) : (size_t)-1; }

size_t pa_stream_readable_size(const pa_stream *s) { return (size_t)-1; }

int pa_stream_peek(pa_stream *s, const void **data, size_t *n) {
    *data = 0;
    *n = 0;
    return -1;
}

int pa_stream_drop(pa_stream *s) { return -1; }

int pa_stream_begin_write(pa_stream *s, void **data, size_t *n) {
    if (!s->id) return -1;
    if (*n == (size_t)-1) *n = s->attr.tlength;
    if (*n > s->size) {
        free(s->buffer);
        s->buffer = malloc(s->size = *n);
    }
    *data = s->buffer;
    return s->buffer ? 0 : -1;
}

int pa_stream_cancel_write(pa_stream *s) { return s->id ? 0 : -1; }

int pa_stream_write(pa_stream *s, const void *data, size_t n, pa_free_cb_t done, int64_t offset, pa_seek_mode_t seek) {
    struct sound_data d = {s->id, data, n};
    if (!s->id) return -1;
    sound_call(SOUND_WRITE, (uint64_t)&d);
    if (done) done((void *)data);
    return 0;
}

static void stream_yes(pa_operation *o) {
    if (o->callback) ((pa_stream_success_cb_t)o->callback)(o->stream, 1, o->data);
}

pa_operation *pa_stream_cork(pa_stream *s, int stop, pa_stream_success_cb_t cb, void *data) {
    if (!s->id) return 0;
    sound_call(stop ? SOUND_PAUSE : SOUND_PLAY, s->id);
    return later(s->context, s, stream_yes, cb, data);
}

int pa_stream_get_latency(pa_stream *s, pa_usec_t *us, int *negative) {
    if (!s->id) return -1;
    *us = sound_call(SOUND_LATENCY, s->id);
    if (negative) *negative = 0;
    return 0;
}

const pa_buffer_attr *pa_stream_get_buffer_attr(pa_stream *s) { return &s->attr; }

const pa_sample_spec *pa_stream_get_sample_spec(pa_stream *s) { return &s->spec; }

// ---- small sums ----
size_t pa_frame_size(const pa_sample_spec *s) {
    static const char size[] = {1, 1, 1, 2, 2, 4, 4, 4, 4, 3, 3, 4, 4};
    return s->format >= 0 && s->format < 13 ? size[s->format] * s->channels : 0;
}

int pa_sample_spec_valid(const pa_sample_spec *s) {
    return (s->format == PA_SAMPLE_U8 || s->format == PA_SAMPLE_S16LE || s->format == PA_SAMPLE_FLOAT32LE ||
            s->format == PA_SAMPLE_S32LE || s->format == PA_SAMPLE_S24LE) &&
           s->rate >= 1000 && s->rate <= 384000 && s->channels > 0 && s->channels <= 8;
}

pa_usec_t pa_bytes_to_usec(uint64_t n, const pa_sample_spec *s) {
    size_t f = pa_frame_size(s);
    return f && s->rate ? n / f * 1000000 / s->rate : 0;
}

pa_usec_t pa_rtclock_now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000; }

double pa_sw_volume_to_linear(pa_volume_t v) {
    double f = (double)v / PA_VOLUME_NORM;
    return f * f * f;
}

pa_volume_t pa_sw_volume_from_linear(double v) { return v <= 0 ? 0 : (pa_volume_t)lround(cbrt(v) * PA_VOLUME_NORM); }

double pa_sw_volume_to_dB(pa_volume_t v) { return v ? 20 * log10(pa_sw_volume_to_linear(v)) : PA_DECIBEL_MININFTY; }

pa_volume_t pa_sw_volume_from_dB(double dB) {
    return dB <= PA_DECIBEL_MININFTY ? 0 : pa_sw_volume_from_linear(pow(10, dB / 20));
}

pa_cvolume *pa_cvolume_set(pa_cvolume *v, unsigned n, pa_volume_t to) {
    v->channels = n;
    for (unsigned i = 0; i < n; i++)
        v->values[i] = to;
    return v;
}

pa_cvolume *pa_cvolume_init(pa_cvolume *v) {
    v->channels = 0;
    return v;
}

pa_volume_t pa_cvolume_max(const pa_cvolume *v) {
    pa_volume_t m = 0;
    for (int i = 0; i < v->channels; i++)
        if (v->values[i] > m) m = v->values[i];
    return m;
}

pa_cvolume *pa_cvolume_scale(pa_cvolume *v, pa_volume_t to) {
    pa_volume_t m = pa_cvolume_max(v);
    for (int i = 0; i < v->channels; i++)
        v->values[i] = m ? (pa_volume_t)((uint64_t)v->values[i] * to / m) : to;
    return v;
}

float pa_cvolume_get_balance(const pa_cvolume *v, const pa_channel_map *m) {
    if (v->channels < 2) return 0;
    double l = v->values[0], r = v->values[1];
    return l == r ? 0 : l > r ? r / l - 1 : 1 - l / r;
}

pa_cvolume *pa_cvolume_set_balance(pa_cvolume *v, const pa_channel_map *m, float b) {
    pa_volume_t most = pa_cvolume_max(v);
    if (v->channels > 1) {
        v->values[0] = b > 0 ? most * (1 - b) : most;
        v->values[1] = b < 0 ? most * (1 + b) : most;
    }
    return v;
}

pa_channel_map *pa_channel_map_init_auto(pa_channel_map *m, unsigned n, pa_channel_map_def_t def) {
    static const pa_channel_position_t p[] = {PA_CHANNEL_POSITION_FRONT_LEFT,   PA_CHANNEL_POSITION_FRONT_RIGHT,
                                              PA_CHANNEL_POSITION_FRONT_CENTER, PA_CHANNEL_POSITION_LFE,
                                              PA_CHANNEL_POSITION_REAR_LEFT,    PA_CHANNEL_POSITION_REAR_RIGHT,
                                              PA_CHANNEL_POSITION_SIDE_LEFT,    PA_CHANNEL_POSITION_SIDE_RIGHT};
    if (!n || n > 8) return 0;
    m->channels = n;
    for (unsigned i = 0; i < n; i++)
        m->map[i] = p[i];
    if (n == 1) m->map[0] = PA_CHANNEL_POSITION_MONO;
    return m;
}

pa_channel_map *pa_channel_map_init_stereo(pa_channel_map *m) {
    return pa_channel_map_init_auto(m, 2, PA_CHANNEL_MAP_DEFAULT);
}

int pa_channel_map_valid(const pa_channel_map *m) { return m->channels > 0 && m->channels <= PA_CHANNELS_MAX; }

int pa_channel_map_can_balance(const pa_channel_map *m) { return m->channels > 1; }

const char *pa_channel_position_to_pretty_string(pa_channel_position_t p) {
    static const char *const n[] = {
        "Mono",       "Front Left", "Front Right",          "Front Center",          "Rear Center", "Rear Left",
        "Rear Right", "Subwoofer",  "Front Left-of-center", "Front Right-of-center", "Side Left",   "Side Right"};
    return p >= 0 && p < 12 ? n[p] : 0;
}

// Nothing asks for what was put in
struct pa_proplist {
    int none;
};

pa_proplist *pa_proplist_new(void) { return calloc(1, sizeof(pa_proplist)); }

void pa_proplist_free(pa_proplist *p) { free(p); }

int pa_proplist_sets(pa_proplist *p, const char *key, const char *value) { return 0; }

const char *pa_proplist_gets(const pa_proplist *p, const char *key) { return 0; }
