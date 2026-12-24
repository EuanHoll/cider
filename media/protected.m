// The connection to ciderfilm.exe, and a film that plays there. WebKit goes on as if our renderers played it: they
// pass the samples on, still encrypted, and the clock follows Windows' player. What comes back is never a picture,
// only that there is one and where the film is.
#import "protected.h"
#import <IOSurface/IOSurface.h>
#include <elfcalls.h>
#include "../native/media/media.h"

extern const struct elf_calls *_elfcalls;
NSString *const SOWProtected = @"SOWProtected";
static uint64_t (*call)(uint32_t what, uint64_t argument);
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableDictionary *hearers;

static double ms(void) { return mach_absolute_time() / 1e6; }

uint32_t SOWFilmNumber(void) {
    static uint32_t last;
    return __sync_add_and_fetch(&last, 1);
}

static void *listen_(void *none) {
    pthread_setname_np("sow.film");
    uint32_t room = 1 << 20;
    char *data = malloc(room);
    for (;;) {
        @autoreleasepool {
            struct film_receive r = {.data = data, .room = room, .wait = 1000};
            if (!call(MEDIA_FILM_RECEIVE, (uint64_t)&r)) continue;
            uint64_t when = mach_absolute_time();
            struct film_message m = r.message;
            NSData *d = [NSData dataWithBytes:data length:m.size];
            dispatch_async(dispatch_get_main_queue(), ^{
                pthread_mutex_lock(&lock);
                NSArray *to = m.id == ~0u ? hearers.allValues : hearers[@(m.id)] ? @[ hearers[@(m.id)] ] : @[];
                pthread_mutex_unlock(&lock);
                for (void (^f)(const struct film_message *, NSData *, uint64_t) in to)
                    f(&m, d, when);
            });
        }
    }
}

static void find(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *l = _elfcalls ? _elfcalls->dlopen("cider-media") : NULL;
        if (l) call = _elfcalls->dlsym(l, "media_call");
    });
}

uint64_t SOWMediaCall(uint32_t what, uint64_t argument) {
    find();
    return call ? call(what, argument) : 0;
}

BOOL SOWFilmSend(struct film_message m, const void *data, size_t size) {
    find();
    m.size = (uint32_t)size;
    struct film_send s = {&m, data};
    if (!call || !call(MEDIA_FILM_SEND, (uint64_t)&s)) return NO;
    static dispatch_once_t first;
    dispatch_once(&first, ^{
        pthread_t t;
        pthread_create(&t, NULL, listen_, NULL);
        pthread_detach(t);
    });
    return YES;
}

void SOWFilmHear(uint32_t number, void (^f)(const struct film_message *, NSData *, uint64_t)) {
    f = [[f copy] autorelease];
    pthread_mutex_lock(&lock);
    if (!hearers) hearers = [NSMutableDictionary new];
    if (f) {
        hearers[@(number)] = f;
    } else {
        [[hearers[@(number)] retain] autorelease];
        [hearers removeObjectForKey:@(number)];
    }
    pthread_mutex_unlock(&lock);
}

BOOL SOWFilmAsk(NSString *q) {
    static pthread_mutex_t one = PTHREAD_MUTEX_INITIALIZER;
    NSData *d = [q dataUsingEncoding:NSUTF8StringEncoding];
    struct film_ask a = {.data = d.bytes, .size = (uint32_t)d.length, .wait = 5000, .soon = 1};
    pthread_mutex_lock(&one);
    if (!call) {
        struct film_message none = {0};
        SOWFilmSend(none, NULL, 0);
    }
    int64_t r = call ? (int64_t)call(MEDIA_FILM_ASK, (uint64_t)&a) : 0;
    pthread_mutex_unlock(&one);
    LOG("PlayReady: %s: %lld", q.UTF8String, r);
    return r == 1;
}

// Pages ask for many types at once and wait for the answer, so each is asked for once. The answers come past the main
// thread, which may be the one that asks.
BOOL SOWFilmCanPlay(NSString *type, int level) {
    static NSMutableDictionary *known;
    static pthread_mutex_t one = PTHREAD_MUTEX_INITIALIZER;
    NSString *k = [NSString stringWithFormat:@"%d %@", level, type];
    pthread_mutex_lock(&one);
    if (!known) known = [NSMutableDictionary new];
    NSNumber *r = known[k];
    if (!r) {
        NSData *d =
            [[NSString stringWithFormat:@"com.microsoft.playready.recommendation%s\n%@", level >= 3000 ? ".3000" : "",
                                        type] dataUsingEncoding:NSUTF8StringEncoding];
        struct film_ask a = {.data = d.bytes, .size = (uint32_t)d.length, .wait = 5000};
        if (!call) {
            struct film_message none = {0};
            SOWFilmSend(none, NULL, 0);
        }
        int64_t answer = call ? (int64_t)call(MEDIA_FILM_ASK, (uint64_t)&a) : 0;
        LOG("PlayReady %d, %s: %lld", level, type.UTF8String, answer);
        r = @(answer == 1);
        if (answer >= 0) known[k] = r;
    }
    BOOL b = r.boolValue;
    pthread_mutex_unlock(&one);
    return b;
}

const struct film_sample *SOWProtection(CMSampleBufferRef s) {
    CMBlockBufferRef b = CMSampleBufferGetDataBuffer(s);
    char *p;
    size_t here, n;
    if (!b || CMBlockBufferGetDataPointer(b, 0, &here, &n, &p) || here < n || n < sizeof(struct film_sample))
        return NULL;
    const struct film_sample *h = (void *)p;
    return h->mark == FILM_MARK && h->flags < 16 && h->iv_size <= 16 && h->crypt < 16 && h->skip < 16 &&
                   h->parts <= (n - sizeof *h) / sizeof(struct film_part)
               ? h
               : NULL;
}

@implementation SOWFilm

- (id)initWithClock:(id<SOWFilmClock>)c timebase:(CMTimebaseRef)b {
    if ((self = [super init])) {
        pthread_mutexattr_t a;
        pthread_mutexattr_init(&a);
        pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE);
        pthread_mutex_init(&lock, &a);
        number = SOWFilmNumber();
        loud = 1;
        base = (void *)CFRetain(b);
        sent[0] = sent[1] = NAN;
        objc_storeWeak(&clock, c);
    }
    return self;
}

- (void)dealloc {
    if (on) {
        SOWFilmHear(number, nil);
        struct film_message m = {FILM_CLOSE, number};
        SOWFilmSend(m, NULL, 0);
    }
    for (int i = 0; i < 2; i++) {
        objc_storeWeak(&renderers[i], nil);
        if (formats[i]) CFRelease(formats[i]);
    }
    objc_storeWeak(&clock, nil);
    CFRelease(base);
    [surface release];
    pthread_mutex_destroy(&lock);
    [super dealloc];
}

static struct film_message message(SOWFilm *me, uint32_t kind, uint32_t track, int64_t time, int64_t duration,
                                   double number) {
    return (struct film_message){kind, me->number, track, 0, time, duration, number};
}

static int64_t units(CMTime t) {
    double s = seconds(t);
    return isnan(s) ? INT64_MIN : (int64_t)llround(s * 1e7);
}

- (void)describe:(CMFormatDescriptionRef)f track:(int)n guarded:(BOOL)g {
    NSData *setup;
    if (n) {
        size_t c = 0;
        const void *cookie = CMAudioFormatDescriptionGetMagicCookie(f, &c);
        setup = SOWSoundSetup(cookie, c);
    } else {
        NSDictionary *x =
            (id)CMFormatDescriptionGetExtension(f, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
        setup = x[@"avcC"] ?: x[@"hvcC"];
    }
    if (!setup.length) LOG("film %u: track %d has no setup", number, n);
    struct film_track t = {CMFormatDescriptionGetMediaSubType(f)};
    t.setup = (uint32_t)setup.length;
    t.encrypted = g;
    if (!n) {
        CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(f);
        t.width = d.width;
        t.height = d.height;
    } else {
        const AudioStreamBasicDescription *a = CMAudioFormatDescriptionGetStreamBasicDescription(f);
        t.codec = 'mp4a';
        if (a) {
            t.rate = a->mSampleRate;
            t.channels = a->mChannelsPerFrame;
        }
        if (setup.length > 1 && (!t.rate || !t.channels)) {
            static const int rates[16] = {96000, 88200, 64000, 48000, 44100, 32000, 24000,
                                          22050, 16000, 12000, 11025, 8000,  7350};
            const uint8_t *p = setup.bytes;
            t.rate = rates[(p[0] & 7) << 1 | p[1] >> 7];
            t.channels = p[1] >> 3 & 15;
        }
    }
    NSMutableData *d = [NSMutableData dataWithBytes:&t length:sizeof t];
    [d appendData:setup];
    SOWFilmSend(message(self, FILM_TRACK, n, 0, 0, 0), d.bytes, d.length);
    if (formats[n]) CFRelease(formats[n]);
    formats[n] = (void *)CFRetain(f);
}

- (void)take:(CMSampleBufferRef)s track:(int)n from:(id<SOWFilmed>)r {
    CMBlockBufferRef b = CMSampleBufferGetDataBuffer(s);
    char *bytes;
    size_t size;
    if (!b || CMBlockBufferGetDataPointer(b, 0, NULL, &size, &bytes)) return;
    pthread_mutex_lock(&lock);
    BOOL first = !on;
    if (first) {
        on = YES;
        __block id me = nil;
        id *weak = calloc(1, sizeof *weak);
        objc_initWeak(weak, self);
        SOWFilmHear(number, ^(const struct film_message *m, NSData *d, uint64_t when) {
            SOWFilm *f = objc_loadWeakRetained(weak);
            [f hear:m when:when];
            [f release];
        });
        LOG("film %u begins", number);
    }
    // WebKit makes a new renderer when the page hides its film and shows it again
    id old = objc_loadWeakRetained(&renderers[n]);
    if (old != r) {
        [self flush:n];
        objc_storeWeak(&renderers[n], r);
    }
    [old release];
    if (!n && isnan(sent[0])) [self show];
    CMFormatDescriptionRef f = CMSampleBufferGetFormatDescription(s);
    if (!formats[n] || !CMFormatDescriptionEqual(formats[n], f))
        [self describe:f track:n guarded:(SOWProtection(s)->flags & FILM_GUARDED) != 0];
    // Left over from the place before a jump
    if (!n && isnan(sent[0]) && !(SOWProtection(s)->flags & FILM_KEY)) {
        pthread_mutex_unlock(&lock);
        return;
    }
    double t = seconds(SOWTimeOf(s));
    if (isnan(sent[n]) || t > sent[n]) sent[n] = t;
    int64_t d = units(CMSampleBufferGetDuration(s));
    SOWFilmSend(message(self, FILM_SAMPLE, n, units(SOWTimeOf(s)), d < 0 ? 0 : d, 0), bytes, size);
    if (first) {
        double was = CMTimebaseGetRate(base);
        rate = was;
        SOWFilmSend(message(self, FILM_SOUND, 0, 0, 0, loud), NULL, 0);
        SOWFilmSend(message(self, FILM_CLOCK, ++turn, units(CMTimebaseGetTime(base)), 0, was), NULL, 0);
        if (was) [self run:0 time:kCMTimeInvalid host:kCMTimeInvalid];
    }
    pthread_mutex_unlock(&lock);
}

- (void)run:(double)r time:(CMTime)t host:(CMTime)h {
    id c = objc_loadWeakRetained(&clock);
    [c sowRun:r time:t host:h];
    [c release];
}

- (BOOL)roomFor:(int)n {
    double now = seconds(CMTimebaseGetTime(base));
    return !on || isnan(sent[n]) || isnan(now) || sent[n] - now < 10;
}

- (BOOL)holds:(int)n {
    double now = seconds(CMTimebaseGetTime(base));
    return on && !isnan(sent[n]) && !(sent[n] <= now);
}

- (void)flush:(int)n {
    pthread_mutex_lock(&lock);
    if (on && !isnan(sent[n])) SOWFilmSend(message(self, FILM_FLUSH, n, 0, 0, 0), NULL, 0);
    sent[n] = NAN;
    pthread_mutex_unlock(&lock);
}

- (BOOL)setRate:(double)r time:(CMTime)t {
    if (!on) return NO;
    pthread_mutex_lock(&lock);
    rate = r;
    SOWFilmSend(message(self, FILM_CLOCK, ++turn, units(t), 0, r), NULL, 0);
    pthread_mutex_unlock(&lock);
    if (r == CMTimebaseGetRate(base) && !CMTIME_IS_NUMERIC(t)) return YES;
    // It goes on when the player does
    [self run:r && !CMTIME_IS_NUMERIC(t) ? CMTimebaseGetRate(base) : 0 time:t host:kCMTimeInvalid];
    return YES;
}

- (void)setLoud:(float)v {
    if (loud == v) return;
    loud = v;
    if (on) SOWFilmSend(message(self, FILM_SOUND, 0, 0, 0, v), NULL, 0);
}

// The film's picture in WebKit's layers: transparent, as wide and high in proportion, and with four pixels by which
// Safari's own process knows it (compat/protectedfilms.m)
- (void)picture:(const struct film_message *)m {
    uint32_t w = m->track & 0xffff, h = m->track >> 16, a = w, b = h;
    if (!w || !h) return;
    while (b) {
        uint32_t c = a % b;
        a = b;
        b = c;
    }
    w /= a;
    h /= a;
    uint32_t k = (15 + w) / w;
    if (w * k < 4096) {
        w *= k;
        h *= k;
    }
    IOSurfaceRef s = IOSurfaceCreate((CFDictionaryRef) @{
        (id)kIOSurfaceWidth : @(w),
        (id)kIOSurfaceHeight : @(h),
        (id)kIOSurfaceBytesPerElement : @4,
        (id)kIOSurfacePixelFormat : @((uint32_t)'BGRA')
    });
    if (!s) return;
    IOSurfaceLock(s, 0, NULL);
    uint32_t *p = IOSurfaceGetBaseAddress(s);
    memset(p, 0, IOSurfaceGetBytesPerRow(s) * h);
    p[0] = FILM_PIXEL_0;
    p[1] = FILM_PIXEL_1;
    p[2] = (uint32_t)m->time;
    p[3] = number << 8 | ((uint32_t)m->number & 255);
    IOSurfaceUnlock(s, 0, NULL);
    [surface release];
    surface = (id)s;
}

- (void)show {
    id r = objc_loadWeakRetained(&renderers[0]);
    if (surface) [r sowFilmShows:surface];
    [r release];
}

// On the main thread
- (void)hear:(const struct film_message *)m when:(uint64_t)when {
    if (m->kind == FILM_SHOWN) {
        LOG("film %u has a picture, %ux%u", number, m->track & 0xffff, m->track >> 16);
        [self picture:m];
        [self show];
    } else if (m->kind == FILM_JUMPED) {
        [self show];
    } else if (m->kind == FILM_COUNT) {
        pictures = m->time;
        dropped = m->duration;
    } else if (m->kind == FILM_FAILED) {
        LOG("film %u failed: 0x%08x", number, (unsigned)(int32_t)(int64_t)m->number);
        for (int i = 0; i < 2; i++) {
            id r = objc_loadWeakRetained(&renderers[i]);
            [r sowFilmFailed:(int32_t)(int64_t)m->number];
            [r release];
        }
    } // the page hears of it as of any film that breaks
    else if (m->kind == FILM_TIME && m->track == turn) {
        double has = CMTimebaseGetRate(base), at = m->time / 1e7, now = seconds(CMTimebaseGetTime(base)),
               old = (mach_absolute_time() - when) / 1e9 + m->duration / 1e7;
        if (m->number > 0) at += old * m->number;
        if (m->number > 0 ? rate > 0 && (has != rate || fabs(at - now) > 0.04) : has > 0) {
            LOG("film %u: %g, clock %g at %g, was %g", number, at, m->number, m->time / 1e7, now);
            [self run:m->number > 0 ? rate : 0
                 time:CMTimeMakeWithSeconds(m->number > 0 ? at : MAX(at, now - 0.1), 1000000)
                 host:kCMTimeInvalid];
        }
        for (int i = 0; i < 2; i++) {
            id r = objc_loadWeakRetained(&renderers[i]);
            [r sowFilmHasRoom];
            [r release];
        }
    }
}

@end
