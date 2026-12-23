// HTTP Live Streaming (RFC 8216) for <video src="….m3u8">: playlists, segments as MPEG-TS, fragmented MP4 or plain AAC, recorded or live, with sound in the
// same files or in a playlist of its own. All of it becomes samples in one table per track, in 1/90000 second from the start of the first list, so the
// player (films.m) need not know. Not here: subtitles, low-latency parts, and streams with DRM, which are refused.
#import "hls.h"
#import <AVFoundation/AVFoundation.h>
#include <CommonCrypto/CommonCryptor.h>

#define AHEAD 30        // seconds that are loaded before they are needed
#define BEHIND 20       // and kept after
#define HZ 90000

static double wall(void) { return CFAbsoluteTimeGetCurrent(); }

#pragma mark Playlists

@interface SOWSegment : NSObject { @public NSURL *url, *map, *key; NSData *iv; double start, length; int64_t number; int part; uint64_t from, size, mapFrom, mapSize; BOOL hole; } @end      // part: counts the discontinuities; within one, the timestamps go on
@implementation SOWSegment - (void)dealloc { [url release]; [map release]; [key release]; [iv release]; [super dealloc]; } @end
@interface SOWVariant : NSObject { @public NSURL *url; double rate; int height; NSString *group, *codecs; } @end
@implementation SOWVariant - (void)dealloc { [url release]; [group release]; [codecs release]; [super dealloc]; } @end
// One playlist of segments that is being played: the pictures, with or without their sound, or sound alone.
@interface SOWLane : NSObject { @public NSURL *url, *mapURL; NSArray *segments; SOWMovie *init; int64_t next, mapFrom; double target, looked, end; BOOL busy, listing, switching, live, whole, changed; int failures, reads; } @end    // next: the number of the segment to load; end: up to where the film is here
@implementation SOWLane - (void)dealloc { [url release]; [mapURL release]; [segments release]; [init release]; [super dealloc]; } @end
@interface SOWChunk : NSObject { @public uint64_t from; NSData *data; double end; } @end
@implementation SOWChunk - (void)dealloc { [data release]; [super dealloc]; } @end

static NSURL *address(NSString *s, NSURL *base) { NSURL *u = [NSURL URLWithString:s relativeToURL:base]; if (!u) u = [NSURL URLWithString:[s stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLFragmentAllowedCharacterSet]] relativeToURL:base]; return u.absoluteURL; }
static NSDictionary *attributes(NSString *s) {  // NAME=value,NAME="a value, with commas"
    NSMutableDictionary *d = [NSMutableDictionary dictionary]; NSUInteger i = 0, n = s.length;
    while (i < n) {
        NSRange e = [s rangeOfString:@"=" options:0 range:NSMakeRange(i, n - i)]; if (!e.length) break; NSString *k = [[s substringWithRange:NSMakeRange(i, e.location - i)] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]; i = e.location + 1;
        BOOL quoted = i < n && [s characterAtIndex:i] == '"'; if (quoted) i++; NSRange q = [s rangeOfString:quoted ? @"\"" : @"," options:0 range:NSMakeRange(i, n - i)]; NSUInteger to = q.length ? q.location : n;
        d[k] = [s substringWithRange:NSMakeRange(i, to - i)]; i = to; if (quoted) { q = [s rangeOfString:@"," options:0 range:NSMakeRange(MIN(i, n), n - MIN(i, n))]; i = q.length ? q.location : n; } i++;
    }
    return d;
}
static NSString *after(NSString *line, NSString *tag) { return [line hasPrefix:tag] ? [line substringFromIndex:tag.length] : nil; }
static NSArray *linesOf(NSData *d) {
    NSString *t = [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease] ?: [[[NSString alloc] initWithData:d encoding:NSISOLatin1StringEncoding] autorelease]; NSMutableArray *a = [NSMutableArray array];
    for (NSString *l in [t componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) { l = [l stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]; if (l.length) [a addObject:l]; } return a;
}
static NSData *hex(NSString *s) { if ([s.lowercaseString hasPrefix:@"0x"]) s = [s substringFromIndex:2]; if (s.length > 32) return nil; uint8_t b[16] = { 0 }; for (NSUInteger i = 0; i < s.length; i++) { unichar c = [s characterAtIndex:s.length - 1 - i]; int v = c <= '9' ? c - '0' : (c | 32) - 'a' + 10; b[15 - i / 2] |= v << i % 2 * 4; } return [NSData dataWithBytes:b length:16]; }

// The segments of a list, or a reason why not. The times go on from the list before it, if there was one.
static NSArray *segments(NSArray *lines, NSURL *base, SOWLane *lane, NSString **why) {
    NSMutableArray *a = [NSMutableArray array]; double length = 0, at = 0; int64_t number = 0, byteAt = 0; int part = 0; uint64_t from = 0, size = 0, mapFrom = 0, mapSize = 0; NSURL *map = nil, *key = nil; NSData *iv = nil; NSString *v; BOOL hole = NO, ended = NO, recorded = NO;
    for (NSString *l in lines) {
        if ((v = after(l, @"#EXTINF:"))) length = MAX(0, v.doubleValue);
        else if ((v = after(l, @"#EXT-X-TARGETDURATION:"))) lane->target = MAX(1, v.doubleValue);
        else if ((v = after(l, @"#EXT-X-MEDIA-SEQUENCE:"))) number = v.longLongValue;
        else if ((v = after(l, @"#EXT-X-DISCONTINUITY-SEQUENCE:"))) part = v.intValue;
        else if ([l isEqual:@"#EXT-X-DISCONTINUITY"]) part++;
        else if ([l isEqual:@"#EXT-X-GAP"]) hole = YES;
        else if ([l isEqual:@"#EXT-X-ENDLIST"]) ended = YES;
        else if ([l isEqual:@"#EXT-X-PLAYLIST-TYPE:VOD"]) recorded = YES;
        else if ((v = after(l, @"#EXT-X-BYTERANGE:"))) { NSArray *p = [v componentsSeparatedByString:@"@"]; size = [p[0] longLongValue]; from = p.count > 1 ? [p[1] longLongValue] : byteAt; }
        else if ((v = after(l, @"#EXT-X-MAP:"))) { NSDictionary *d = attributes(v); map = address(d[@"URI"] ?: @"", base); NSArray *p = [d[@"BYTERANGE"] componentsSeparatedByString:@"@"]; mapSize = p ? [p[0] longLongValue] : 0; mapFrom = p.count > 1 ? [p[1] longLongValue] : 0; }
        else if ((v = after(l, @"#EXT-X-KEY:"))) {  // a key that lies open beside the film is part of the format; anything else is DRM
            NSDictionary *d = attributes(v); NSString *m = d[@"METHOD"], *f = d[@"KEYFORMAT"]; key = nil; iv = nil; if ([m isEqual:@"NONE"]) continue;
            if (![m isEqual:@"AES-128"] || (f && ![f isEqual:@"identity"])) { *why = @"it is protected (DRM)"; return nil; } key = address(d[@"URI"] ?: @"", base); iv = d[@"IV"] ? hex(d[@"IV"]) : nil;
        } else if (![l hasPrefix:@"#"]) {
            SOWSegment *s = [[SOWSegment new] autorelease]; s->url = [address(l, base) retain]; s->length = length; s->start = at; s->number = number++; s->part = part; s->from = from; s->size = size; s->hole = hole || !s->url; s->map = [map retain]; s->mapFrom = mapFrom; s->mapSize = mapSize;
            if (key) { uint8_t b[16] = { 0 }; for (int i = 0; i < 8; i++) b[15 - i] = (uint64_t)s->number >> i * 8; s->key = [key retain]; s->iv = [iv ?: [NSData dataWithBytes:b length:16] retain]; }
            byteAt = from + size; at += length; size = from = 0; hole = NO; [a addObject:s];
        }
    }
    if (!a.count && !lane->segments) { *why = @"its playlist is empty"; return nil; }
    if (a.count && lane->segments.count) {  // where the new list stands beside the old one
        SOWSegment *first = a[0], *l = lane->segments.lastObject; double move = l->start + l->length + MAX(0, first->number - l->number - 1) * lane->target; BOOL found = NO;
        for (SOWSegment *o in lane->segments) if (o->number == first->number) { move = o->start; found = YES; break; }
        if (!found && first->number <= l->number) for (SOWSegment *n in a) if (n->number == ((SOWSegment *)lane->segments[0])->number) { move = ((SOWSegment *)lane->segments[0])->start - n->start; break; }
        for (SOWSegment *s in a) s->start += move;
    }
    lane->live = !ended && !recorded; return a;
}

#pragma mark MPEG-TS and AAC

struct es { int pid, kind; NSMutableData *data; struct mark { size_t at; int64_t pts, dts; } *marks; int count; };
static BOOL note(struct es *e, int64_t pts, int64_t dts) { if (!(e->count & (e->count - 1))) { void *m = realloc(e->marks, MAX(e->count * 2, 1) * sizeof *e->marks); if (!m) return NO; e->marks = m; } e->marks[e->count++] = (struct mark){ e->data.length, pts, dts }; return YES; }
static int64_t stamp(const uint8_t *p) { return (int64_t)(p[0] >> 1 & 7) << 30 | p[1] << 22 | (p[2] >> 1) << 15 | p[3] << 7 | p[4] >> 1; }

typedef struct { const uint8_t *p; size_t n, at; } Bits;
static uint32_t bit(Bits *b, int count) { uint32_t v = 0; while (count--) { v = v << 1 | (b->at < b->n * 8 ? b->p[b->at / 8] >> (7 - b->at % 8) & 1 : 0); b->at++; } return v; }
static uint32_t ue(Bits *b) { int z = 0; while (z < 32 && b->at < b->n * 8 && !bit(b, 1)) z++; return z ? (1u << z) - 1 + bit(b, z) : 0; }
static int se(Bits *b) { uint32_t v = ue(b); return v & 1 ? (v + 1) / 2 : -(int)(v / 2); }
static CGSize sizeOf(const uint8_t *sps, size_t n) {
    uint8_t clean[512]; size_t c = 0; for (size_t i = 1, zeros = 0; i < n && c < sizeof clean; i++) { if (zeros >= 2 && sps[i] == 3) { zeros = 0; continue; } zeros = sps[i] ? 0 : zeros + 1; clean[c++] = sps[i]; }
    Bits b = { clean, c, 0 }; int profile = bit(&b, 8), chroma = 1; bit(&b, 16); ue(&b);
    if (profile == 100 || profile == 110 || profile == 122 || profile == 244 || profile == 44 || profile == 83 || profile == 86 || profile == 118 || profile == 128) {
        chroma = ue(&b); if (chroma == 3) bit(&b, 1); ue(&b); ue(&b); bit(&b, 1);
        if (bit(&b, 1)) for (int i = 0; i < (chroma == 3 ? 12 : 8); i++) if (bit(&b, 1)) { int last = 8, next = 8; for (int j = 0; j < (i < 6 ? 16 : 64); j++) { if (next) next = (last + se(&b) + 256) % 256; last = next ?: last; } }
    }
    ue(&b); int order = ue(&b); if (!order) ue(&b); else if (order == 1) { bit(&b, 1); se(&b); se(&b); int k = ue(&b); while (k-- > 0 && b.at < b.n * 8) se(&b); } ue(&b); bit(&b, 1);
    int w = (ue(&b) + 1) * 16, h = (ue(&b) + 1) * 16, frames = bit(&b, 1); if (!frames) h *= 2, bit(&b, 1); bit(&b, 1); if (bit(&b, 1)) { int l = ue(&b), r = ue(&b), t = ue(&b), u = ue(&b), x = chroma == 1 || chroma == 2 ? 2 : 1, y = (chroma == 1 ? 2 : 1) * (2 - frames); w -= (l + r) * x; h -= (t + u) * y; }
    return CGSizeMake(w, h);
}

@interface SOWStream () - (BOOL)add:(NSData *)d of:(SOWSegment *)s to:(SOWLane *)lane; - (void)pump; @end
// The samples of one segment before they join the film: with the timestamps of the stream itself.
struct piece { NSMutableData *out; CMFormatDescriptionRef format[2]; CGSize size; SOWSample *s[2]; size_t n[2]; };
static SOWSample *put(struct piece *p, int k, SOWSample s) { if (!(p->n[k] & (p->n[k] - 1))) { void *m = realloc(p->s[k], MAX(p->n[k] * 2, 1) * sizeof s); if (!m) return NULL; p->s[k] = m; } p->s[k][p->n[k]] = s; return &p->s[k][p->n[k]++]; }

static void pictures(struct es *e, struct piece *out) {
    const uint8_t *all = e->data.bytes; size_t total = e->data.length; NSData *sps = nil; NSMutableArray *pps = [NSMutableArray array];
    for (int i = 0; i < e->count; i++) {
        const uint8_t *p = all + e->marks[i].at, *end = i + 1 < e->count ? all + e->marks[i + 1].at : all + total; size_t from = out->out.length; BOOL key = NO, some = NO;
        while (p + 3 < end && !(p[0] == 0 && p[1] == 0 && p[2] == 1)) p++;
        while (p + 3 < end) {  // from one start code to the next
            p += 3; const uint8_t *q = p; while (q + 2 < end && !(q[0] == 0 && q[1] == 0 && q[2] <= 1)) { const uint8_t *z = memchr(q + 1, 0, end - q - 1); q = z && z + 2 < end ? z : end; if (q == end) break; } if (q + 2 >= end) q = end; size_t n = q - p; int kind = n ? p[0] & 31 : 0;
            if (kind == 7) sps = [NSData dataWithBytes:p length:n]; else if (kind == 8) { NSData *x = [NSData dataWithBytes:p length:n]; if (pps.count < 31 && n < 65536 && ![pps containsObject:x]) [pps addObject:x]; }
            if (kind && kind != 9 && kind != 12) { uint8_t l[4] = { n >> 24, n >> 16, n >> 8, n }; [out->out appendBytes:l length:4]; [out->out appendBytes:p length:n]; if (kind == 5) key = YES; if (kind <= 5) some = YES; }
            if (kind == 7) key = YES; p = q; while (p + 2 < end && !(p[0] == 0 && p[1] == 0 && p[2] == 1)) p++; if (p + 2 >= end) break;
        }
        if (some) put(out, 0, (SOWSample){ from, out->out.length - from, 0, e->marks[i].dts, (int32_t)(e->marks[i].pts - e->marks[i].dts), key, 0 });
    }
    if (sps.length < 4 || !pps.count) return; const uint8_t *x = sps.bytes; NSMutableData *c = [NSMutableData data]; uint8_t head[8] = { 1, x[1], x[2], x[3], 0xff, 0xe1, sps.length >> 8, sps.length }, many = pps.count;
    [c appendBytes:head length:8]; [c appendData:sps]; [c appendBytes:&many length:1]; for (NSData *x in pps) { uint8_t l[2] = { x.length >> 8, x.length }; [c appendBytes:l length:2]; [c appendData:x]; } CGSize s = out->size = sizeOf(x, sps.length); if (s.width < 16 || s.height < 16 || s.width > 8192 || s.height > 8192) return;
    CMVideoFormatDescriptionCreate(NULL, kCMVideoCodecType_H264, s.width, s.height, (CFDictionaryRef)@{ (id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: @{ @"avcC": c } }, &out->format[0]);
    for (size_t i = 0; i < out->n[0]; i++) { int64_t d = i + 1 < out->n[0] ? out->s[0][i + 1].decode - out->s[0][i].decode : i ? out->s[0][i - 1].duration : HZ / 30; out->s[0][i].duration = d > 0 && d < HZ * 10 ? (uint32_t)d : HZ / 30; }
}
static void sounds(struct es *e, struct piece *out) {  // ADTS frames; a timestamp is that of the first frame that begins after it
    static const int rates[16] = { 96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350 }; const uint8_t *p = e->data.bytes; size_t n = e->data.length, i = 0, base = out->out.length; int m = 0, since = 0; int64_t time = e->count ? e->marks[0].pts : 0; [out->out appendData:e->data];
    while (i + 7 <= n) {
        if (p[i] != 0xff || (p[i + 1] & 0xf6) != 0xf0) { i++; continue; } int rate = rates[p[i + 2] >> 2 & 15], channels = (p[i + 2] & 1) << 2 | p[i + 3] >> 6, head = p[i + 1] & 1 ? 7 : 9; size_t l = (p[i + 3] & 3) << 11 | p[i + 4] << 3 | p[i + 5] >> 5; if (!rate || l <= head) { i++; continue; } if (i + l > n) break;
        while (m < e->count && e->marks[m].at <= i) time = e->marks[m++].pts, since = 0;
        if (!out->format[1]) { uint8_t c[2] = { 2 << 3 | (p[i + 2] >> 2 & 15) >> 1, (p[i + 2] >> 2 & 1) << 7 | channels << 3 }; AudioStreamBasicDescription a = { rate, kAudioFormatMPEG4AAC, 0, 0, 1024, 0, channels == 7 ? 8 : channels ?: 2 }; CMAudioFormatDescriptionCreate(NULL, &a, 0, NULL, 2, c, NULL, &out->format[1]); }
        put(out, 1, (SOWSample){ base + i + head, l - head, 1024 * HZ / rate, time + (int64_t)since++ * 1024 * HZ / rate, 0, YES, 0 }); i += l;
    }
}
static BOOL transport(NSData *d, struct piece *out) {
    const uint8_t *p = d.bytes; size_t n = d.length; int program = -1; struct es es[2] = { { -1 }, { -1 } }; for (int k = 0; k < 2; k++) es[k].data = [NSMutableData data];
    for (size_t i = 0; i + 188 <= n; i += 188) {
        const uint8_t *q = p + i; if (q[0] != 0x47) { size_t j = i + 1; while (j + 188 < n && !(p[j] == 0x47 && p[j + 188] == 0x47)) j++; if (j + 188 >= n) break; i = j - 188; continue; }
        int pid = (q[1] & 31) << 8 | q[2], start = q[1] & 64, has = q[3] >> 4 & 3; const uint8_t *b = q + 4, *end = q + 188; if (!(has & 1)) continue; if (has & 2) b += 1 + b[0]; if (b >= end) continue;
        if (pid == 0 || pid == program) {
            if (!start) continue; b += 1 + b[0]; if (b + 12 > end) continue; int l = (b[1] & 15) << 8 | b[2]; const uint8_t *stop = MIN(end, b + 3 + l - 4); if (pid == 0) { for (b += 8; b + 4 <= stop; b += 4) if (b[0] << 8 | b[1]) { program = (b[2] & 31) << 8 | b[3]; break; } continue; }
            b += 10; b += 2 + ((b[0] & 15) << 8 | b[1]);
            for (; b + 5 <= stop; b += 5 + ((b[3] & 15) << 8 | b[4])) { int kind = b[0], to = (b[1] & 31) << 8 | b[2], k = kind == 0x1b ? 0 : kind == 0x0f ? 1 : -1; if (k >= 0 && es[k].pid < 0) es[k].pid = to, es[k].kind = kind; else if (k < 0) { static uint8_t told[32]; if (!(told[kind >> 3] & 1 << (kind & 7))) { told[kind >> 3] |= 1 << (kind & 7); LOG("stream: data of kind %x left out", kind); } } }
            continue;
        }
        struct es *e = pid == es[0].pid ? &es[0] : pid == es[1].pid ? &es[1] : NULL; if (!e) continue;
        if (start && b + 9 <= end && b[0] == 0 && b[1] == 0 && b[2] == 1) { int f = b[7] >> 6; const uint8_t *body = b + 9 + b[8]; if (f & 2 && b + 14 <= end) { int64_t t = stamp(b + 9); note(e, t, f == 3 && b + 19 <= end ? stamp(b + 14) : t); } b = body; } else if (!e->count) continue;
        if (b < end) [e->data appendBytes:b length:end - b];
    }
    for (int k = 0; k < 2; k++) for (int i = 1; i < es[k].count; i++) { struct mark *m = es[k].marks; int64_t was = m[i - 1].dts, d = m[i].dts - was, w = d < -(1ll << 32) ? 1ll << 33 : 0; if (w) m[i].dts += w, m[i].pts += w; if (m[i].pts < m[i].dts - (1ll << 32)) m[i].pts += 1ll << 33; }        // 33 bits run over after a day
    pictures(&es[0], out); sounds(&es[1], out); free(es[0].marks); free(es[1].marks); return out->n[0] || out->n[1];
}
static BOOL plainSound(NSData *d, struct piece *out) {  // AAC, with its time in a tag of Apple's
    struct es e = { 0 }; const uint8_t *p = d.bytes; size_t n = d.length, i = 0; int64_t t = 0; static const char name[] = "com.apple.streaming.transportStreamTimestamp";
    while (i + 10 < n && !memcmp(p + i, "ID3", 3)) { size_t l = 10 + ((p[i + 6] & 127) << 21 | (p[i + 7] & 127) << 14 | (p[i + 8] & 127) << 7 | (p[i + 9] & 127)); if (l > n - i) return NO; const uint8_t *x = memmem(p + i, l, name, sizeof name); if (x && x + sizeof name + 8 <= p + i + l) { x += sizeof name; for (int k = 0; k < 8; k++) t = t << 8 | x[k]; } i += l; }
    e.data = [NSMutableData data]; note(&e, t & 0x1ffffffffll, t); [e.data appendBytes:p + i length:n - i]; sounds(&e, out); free(e.marks); return out->n[1] > 0;
}
static int64_t rescale(int64_t v, uint32_t from) { return v / from * HZ + v % from * HZ / from; }
static BOOL fragments(NSData *d, SOWMovie *init, struct piece *out) {
    if (!init) return NO; const uint8_t *p = d.bytes; SOWBox all = { p, p + d.length }, b; uint32_t type; SOWPending *due = NULL; size_t room = 0; [out->out appendData:d];
    while (left(&all)) {
        const uint8_t *at = all.p; if (!SOWNextBox(&all, &b, &type)) break; if (type != 'moof') continue; size_t c = SOWReadFragment(init, b, at - p, &due, &room);
        for (size_t i = 0; i < c; i++) {
            SOWMovieTrack *t = due[i].t; SOWSample s = due[i].s; if (s.at + s.size > d.length) continue; int k = t->video ? 0 : 1; if (!out->format[k]) { out->format[k] = (void *)CFRetain(t->format); if (!k) out->size = t->size; }
            int64_t from = rescale(s.decode - t->start, t->scale), to = rescale(s.decode - t->start + s.duration, t->scale); s.shift = (int32_t)(rescale(s.decode - t->start + s.shift, t->scale) - from); s.decode = from; s.duration = (uint32_t)(to - from); put(out, k, s);
        }
    }
    free(due); return out->n[0] || out->n[1];
}

#pragma mark The stream

@implementation SOWStream
- (id)initWithFile:(SOWFile *)f text:(NSData *)d {
    if (!(self = [super init])) return nil; file = [f retain]; chunks = [NSMutableArray new]; offsets = [NSMutableDictionary new]; keys = [NSMutableDictionary new]; variant = -1; at = NAN; NSArray *lines = linesOf(d); NSURL *base = f->final ?: f->url; BOOL master = NO; for (NSString *l in lines) master |= [l hasPrefix:@"#EXT-X-STREAM-INF:"];
    if (!master) { SOWLane *l = lanes[0] = [SOWLane new]; l->url = [base retain]; [self list:lines of:base for:l]; return self; }
    NSMutableArray *found = [NSMutableArray array]; NSMutableDictionary *sound = [NSMutableDictionary dictionary]; NSDictionary *next = nil; NSString *v;
    for (NSString *l in lines) {
        if ((v = after(l, @"#EXT-X-STREAM-INF:"))) next = attributes(v);
        else if ((v = after(l, @"#EXT-X-MEDIA:"))) { NSDictionary *a = attributes(v); NSString *g = a[@"GROUP-ID"]; if ([a[@"TYPE"] isEqual:@"AUDIO"] && g && (!sound[g] || [a[@"DEFAULT"] isEqual:@"YES"])) sound[g] = a[@"URI"] ? address(a[@"URI"], base) : (id)[NSNull null]; }
        else if (![l hasPrefix:@"#"] && next) {
            SOWVariant *x = [[SOWVariant new] autorelease]; x->url = [address(l, base) retain]; x->rate = [next[@"AVERAGE-BANDWIDTH"] ?: next[@"BANDWIDTH"] doubleValue]; x->height = [[[next[@"RESOLUTION"] componentsSeparatedByString:@"x"] lastObject] intValue]; x->codecs = [[next[@"CODECS"] ?: @"" lowercaseString] retain]; x->group = [next[@"AUDIO"] retain]; if (x->url) [found addObject:x]; next = nil;
        }
    }
    // Only what we can decode; of the kinds of video the one with the most hardware behind it, and never two kinds in turn.
    BOOL (^plays)(SOWVariant *) = ^BOOL(SOWVariant *x) { for (NSString *c in [x->codecs componentsSeparatedByString:@","]) { c = [c stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]; if (c.length && !SOWCanPlay([NSString stringWithFormat:@"video/mp4; codecs=\"%@\"", c], NO)) return NO; } return x->height <= 1088; };
    BOOL (^pictured)(SOWVariant *) = ^BOOL(SOWVariant *x) { return x->height || [x->codecs containsString:@"avc"] || [x->codecs containsString:@"hvc"] || [x->codecs containsString:@"hev"]; }; NSMutableArray *use = [NSMutableArray array]; BOOL film = NO, h264 = NO;
    for (SOWVariant *x in found) if (plays(x)) { film |= pictured(x); h264 |= [x->codecs containsString:@"avc"]; } for (SOWVariant *x in found) if (plays(x) && (!film || pictured(x)) && (!h264 || [x->codecs containsString:@"avc"])) [use addObject:x];
    if (!use.count) { why = [found.count ? @"none of its qualities can be decoded here" : @"its playlist is empty" retain]; return self; }
    variants = [[use sortedArrayUsingComparator:^NSComparisonResult(SOWVariant *a, SOWVariant *b) { return a->rate < b->rate ? -1 : a->rate > b->rate; }] retain]; variant = 0; for (int i = 0; i < variants.count; i++) { SOWVariant *x = variants[i]; if (x->rate < 3e6 && x->height <= 720) variant = i; }
    SOWVariant *x = variants[variant]; SOWLane *l = lanes[0] = [SOWLane new]; l->url = [x->url retain]; id s = x->group ? sound[x->group] : nil; if (s && s != [NSNull null] && ![s isEqual:x->url]) { l = lanes[1] = [SOWLane new]; l->url = [s retain]; }
    LOG("stream: %lu qualities, begins with %d lines, %.0f kbit/s, sound %s", (unsigned long)variants.count, x->height, x->rate / 1000, lanes[1] ? "apart" : "with the pictures"); [self pump]; return self;
}
- (void)dealloc { [file release]; [lanes[0] release]; [lanes[1] release]; [movie release]; [why release]; [variants release]; [chunks release]; [offsets release]; [keys release]; [super dealloc]; }
- (void)tell { if (file->news) file->news(); }
- (void)fail:(NSString *)w { if (why) return; why = [w retain]; LOG("stream: %s", w.UTF8String); if (ready && !file->failure) file->failure = [[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorResourceUnavailable userInfo:@{ NSLocalizedDescriptionKey: w }] retain]; dispatch_async(file->work, ^{ [self tell]; }); }
- (NSData *)read:(uint64_t)at length:(size_t)n { for (SOWChunk *c in chunks.reverseObjectEnumerator) if (at >= c->from) return at + n <= c->from + c->data.length ? [c->data subdataWithRange:NSMakeRange((NSUInteger)(at - c->from), n)] : nil; return nil; }

- (void)list:(NSArray *)lines of:(NSURL *)base for:(SOWLane *)l {
    NSString *w = nil; NSArray *a = segments(lines, base, l, &w); if (!a) { [self fail:w]; return; } if (!a.count) return; SOWSegment *first = a[0], *last = a.lastObject; BOOL begins = !l->segments; l->changed = begins || ((SOWSegment *)l->segments.lastObject)->number != last->number; [l->segments release]; l->segments = [a retain]; l->looked = wall();
    if (l == lanes[0]) { live = l->live; if (!live && movie && isinf(movie->length)) movie->length = last->start + last->length; from = first->start; edge = last->start + last->length; target = l->target; }
    if (begins && l == lanes[0]) { if (live) { double to = MAX(from, edge - 3 * target); for (SOWSegment *s in a) if (s->start <= to + 0.01) start = s->start; } l->end = start; }
    if (begins && l == lanes[0]) { for (SOWSegment *s in a) if (s->start <= start + 0.01) l->next = s->number; if (lanes[1] && ((SOWLane *)lanes[1])->segments) [self align:lanes[1]]; }
    else if (begins) [self align:l];
}
// A list that joins later: its segments get the times of the pictures' list, by their numbers, which run side by side in live streams.
- (void)align:(SOWLane *)l {
    SOWLane *v = lanes[0]; if (l == v || !v->segments || !l->segments) return; double move = 0, to = MAX(v->end, start); if (live) { SOWSegment *a = l->segments.lastObject, *b = v->segments.lastObject; move = b->start + b->length - a->start - a->length; for (SOWSegment *s in v->segments) if (s->number == a->number) move = s->start + s->length - a->start - a->length; }
    for (SOWSegment *s in l->segments) s->start += move; [self aim:l at:to];
}
- (void)aim:(SOWLane *)l at:(double)to { if (!l->segments.count) return; l->next = ((SOWSegment *)l->segments[0])->number; for (SOWSegment *s in l->segments) if (s->start <= to + 0.05) l->next = s->number, l->end = s->start; }

- (void)load:(SOWLane *)l {  // its playlist, for the first time or once more
    l->listing = YES; NSURL *u = l->url; double asked = wall();
    [file get:u from:0 length:0 done:^(NSData *d, NSURL *at, double s) {
        l->listing = NO; l->looked = asked; if (u == l->url) { if (!d) { l->reads++; LOG("stream: a playlist did not come (%d)", l->reads); if (l->reads > 5) [self fail:@"its playlist does not come"]; } else { l->reads = 0; [self list:linesOf(d) of:at ?: u for:l]; } } [self pump]; [self tell];
    }];
}
- (void)get:(SOWSegment *)s for:(SOWLane *)l {
    l->busy = YES; int t = turn;
    void (^over)(BOOL, BOOL) = [[^(BOOL ok, BOOL again) {
        if (t == turn) { l->busy = NO; if (ok || !again || ++l->failures > 3) { if (!ok && !live && !again) [self fail:@"a part of it cannot be read"]; else if (!ok) { LOG("stream: part %lld left out", s->number); if (!live && l->failures > 3) [self fail:@"a part of it does not come"]; } l->failures = 0; l->next = s->number + 1; l->end = s->start + s->length; } }
        [self pump]; [self tell];
    } copy] autorelease];
    void (^body)(void) = [[^{
        [file get:s->url from:s->from length:s->size done:^(NSData *d, NSURL *at, double sec) {
            if (!d) { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), file->work, ^{ @autoreleasepool { over(NO, YES); } }); return; }
            if (t != turn) { over(NO, YES); return; } if (sec > 0.005 && l == lanes[0]) { double now = d.length * 8 / sec; speed = speed ? speed * 0.6 + now * 0.4 : now; LOG("stream: part %lld, %.1f s, %lu KB in %.2f s", s->number, s->length, (unsigned long)d.length / 1024, sec); }
            if (s->key) { NSData *k = keys[s->key.absoluteString]; NSMutableData *x = [NSMutableData dataWithLength:d.length + 16]; size_t n = 0; if (k.length != 16 || CCCrypt(kCCDecrypt, kCCAlgorithmAES128, kCCOptionPKCS7Padding, k.bytes, 16, s->iv.bytes, d.bytes, d.length, x.mutableBytes, x.length, &n)) { over(NO, NO); return; } x.length = n; d = x; }
            over([self add:d of:s to:l], NO);
        }];
    } copy] autorelease];
    void (^mapped)(void) = [[^{
        if (!s->map || (l->init && [s->map isEqual:l->mapURL] && s->mapFrom == l->mapFrom)) { body(); return; }
        [file get:s->map from:s->mapFrom length:s->mapSize done:^(NSData *d, NSURL *at, double sec) {
            if (!d) { over(NO, YES); return; } SOWBox moov; if (!SOWFindBox((SOWBox){ d.bytes, (uint8_t *)d.bytes + d.length }, &moov, 'moov')) { over(NO, NO); return; } SOWMovie *m = SOWReadMovie(moov); if (!m || m->protected) { [self fail:m || !l->init ? @"it is protected, or nothing in it can be played" : @"its description cannot be read"]; over(NO, NO); return; }
            [l->init release]; l->init = [m retain]; [l->mapURL release]; l->mapURL = [s->map retain]; l->mapFrom = s->mapFrom; body();
        }];
    } copy] autorelease];
    if (!s->key || keys[s->key.absoluteString]) { mapped(); return; }
    [file get:s->key from:0 length:0 done:^(NSData *d, NSURL *at, double sec) { if (d.length != 16) { over(NO, YES); return; } keys[s->key.absoluteString] = d; mapped(); }];
}
- (void)pump {
    if (why || file->closed) return; if (!ready && !ticking) { ticking = YES; dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), file->work, ^{ @autoreleasepool { ticking = NO; [self pump]; } }); }  // later the player's clock comes by
    for (int i = 0; i < 2; i++) {
        SOWLane *l = lanes[i]; if (!l) continue; double age = wall() - l->looked, playing = isnan(at) ? start : at;
        if (!l->listing && (!l->segments ? age > 1 : l->live && age > (l->changed ? l->target : l->target / 2))) [self load:l];
        if (l->busy || l->switching || !l->segments || (i && !((SOWLane *)lanes[0])->segments)) continue; if (l->end > playing + AHEAD) continue; SOWSegment *s = nil; for (SOWSegment *x in l->segments) if (x->number >= l->next) { s = x; break; }
        if (!s) { if (!l->live) { l->whole = YES; whole = (!lanes[0] || ((SOWLane *)lanes[0])->whole) && (!lanes[1] || ((SOWLane *)lanes[1])->whole); } continue; } l->whole = whole = NO;
        if (s->hole) { l->next = s->number + 1; l->end = s->start + s->length; continue; }
        if (!i && variants.count > 1 && ready && !l->listing && [self choose:l->end - playing]) continue; [self get:s for:l];
    }
}
// Another quality, by the speed at which the last parts came and how much is in store. The new list goes on at the same time or number.
- (BOOL)choose:(double)store {
    int to = 0; for (int i = 0; i < variants.count; i++) { SOWVariant *x = variants[i]; if (x->rate < speed * (i > variant ? 0.6 : 0.8)) to = i; } if (!speed || to == variant || (to > variant && store < 10) || (to < variant && store > 20)) return NO; SOWVariant *x = variants[to];
    LOG("stream: %d lines at %.0f kbit/s from here on (%.0f kbit/s come in, %.0f s in store)", x->height, x->rate / 1000, speed / 1000, store); variant = to; SOWLane *l = lanes[0]; [l->url autorelease]; l->url = [x->url retain]; NSArray *old = l->segments; int64_t next = l->next; double end = l->end; l->listing = l->switching = YES; NSURL *u = l->url; int t = turn;
    [file get:u from:0 length:0 done:^(NSData *d, NSURL *at_, double s) {
        l->listing = l->switching = NO; NSString *w = nil; NSArray *a = nil; if (d && t == turn) { NSArray *was = l->segments; l->segments = nil; a = segments(linesOf(d), at_ ?: u, l, &w); l->segments = was; }
        if (a.count) {
            if (l->live) { SOWSegment *f = a[0], *z = old.lastObject; double move = z->start + (f->number - z->number) * l->target; for (SOWSegment *o in old) for (SOWSegment *n in a) if (o->number == n->number) { move = o->start - n->start; goto found; } found: for (SOWSegment *n in a) n->start += move; l->next = next; }
            else { l->next = ((SOWSegment *)a.lastObject)->number + 1; for (SOWSegment *n in a.reverseObjectEnumerator) if (n->start + n->length / 2 > end) l->next = n->number; }
            [l->segments release]; l->segments = [a retain]; l->looked = wall(); l->changed = YES; [l->init release]; l->init = nil;
        } [self pump];
    }];
    return YES;
}

- (SOWMovieTrack *)track:(int)k format:(CMFormatDescriptionRef)f size:(CGSize)size index:(uint16_t *)index {
    if (!movie) { movie = [SOWMovie new]; movie->tracks = [NSMutableArray new]; movie->length = live ? INFINITY : edge; } SOWMovieTrack *t = nil; for (SOWMovieTrack *x in movie->tracks) if (x->video == !k) t = x;
    if (!t) { if (ready || !f) return nil; t = [[SOWMovieTrack new] autorelease]; t->number = k + 1; t->video = !k; t->scale = HZ; t->turn = CGAffineTransformIdentity; t->size = size; t->format = (void *)CFRetain(f); t->formats = [NSMutableArray new]; t->asset = movie; [movie->tracks insertObject:t atIndex:k ? movie->tracks.count : 0]; }
    if (f) { NSUInteger i = 0; while (i < t->formats.count && !CMFormatDescriptionEqual((CMFormatDescriptionRef)t->formats[i], f)) i++; if (i == t->formats.count) [t->formats addObject:(id)f]; *index = i; } else *index = MAX(t->formats.count, 1) - 1; return t;
}
- (BOOL)add:(NSData *)d of:(SOWSegment *)s to:(SOWLane *)lane {
    const uint8_t *p = d.bytes; struct piece x = { [NSMutableData dataWithCapacity:d.length] }; BOOL ok = NO; if (d.length < 8) return NO;
    if (p[0] == 0x47 && (d.length < 189 || p[188] == 0x47)) ok = transport(d, &x); else if (!memcmp(p, "ID3", 3) || (p[0] == 0xff && (p[1] & 0xf6) == 0xf0)) ok = plainSound(d, &x); else ok = fragments(d, lane->init, &x);
    if (ok) {
        // The stream's clock starts anywhere; at the first part, and after each discontinuity, its place on ours comes from the list. Sound and pictures share it.
        int64_t first = INT64_MAX, want = llround(s->start * HZ); for (int k = 0; k < 2; k++) if (x.n[k]) first = MIN(first, x.s[k][0].decode + (k ? 0 : x.s[k][0].shift)); NSNumber *part = @(s->part), *o = offsets[part]; int64_t move = o ? o.longLongValue : want - first;
        if (o) { int64_t away = first + move - want, turns = llround((double)away / (1ll << 33)); move -= turns * (1ll << 33); if (llabs(first + move - want) > 60ll * HZ) { LOG("stream: the times jump by %.1f s in part %lld", (double)(first + move - want) / HZ, s->number); move = want - first; o = nil; } }
        if (!o) offsets[part] = @(move); SOWChunk *c = [[SOWChunk new] autorelease]; c->from = place; c->data = [x.out retain]; c->end = s->start + s->length; [chunks addObject:c]; place += x.out.length;
        for (int k = 0; k < 2; k++) {
            if (!x.n[k] || (k == 1 && lane == lanes[0] && lanes[1]) || (k == 0 && lane != lanes[0])) continue; uint16_t index = 0; SOWMovieTrack *t = [self track:k format:x.format[k] size:x.size index:&index]; if (!t) continue;
            for (size_t i = 0; i < x.n[k]; i++) {
                SOWSample q = x.s[k][i]; q.at += c->from; q.decode += move; q.format = index; if (t->count && q.decode + q.duration / 2 < t->next && k) continue;  // sound that is there already
                if (!(t->count & (t->count - 1))) { SOWSample *more = realloc(t->samples, MAX(t->count * 2, 1) * sizeof q); if (!more) break; t->samples = more; } t->samples[t->count++] = q; t->next = q.decode + q.duration;
            }
        }
        BOOL both = !lanes[1]; for (SOWMovieTrack *t in movie->tracks) both |= !t->video; BOOL pictures = !lanes[1]; for (SOWMovieTrack *t in movie->tracks) pictures |= t->video; if (!ready && both && pictures) { ready = YES; LOG("stream: %s, starts at %.1f of %.1f s", live ? "live" : "recorded", start, edge); }
    }
    for (int k = 0; k < 2; k++) { if (x.format[k]) CFRelease(x.format[k]); free(x.s[k]); } return ok;
}
- (void)keep:(double)now { at = now; [self pump]; BOOL gone = NO; while (chunks.count > 2 && ((SOWChunk *)chunks[0])->end < now - BEHIND) { [chunks removeObjectAtIndex:0]; gone = YES; } cutting |= gone; }
- (void)cut:(size_t *)first {
    first[0] = first[1] = 0; if (!cutting) return; cutting = NO; uint64_t least = chunks.count ? ((SOWChunk *)chunks[0])->from : place; int i = 0;
    for (SOWMovieTrack *t in movie->tracks) { size_t n = 0; while (n < t->count && t->samples[n].at < least) n++; if (n) { memmove(t->samples, t->samples + n, (t->count - n) * sizeof *t->samples); t->count -= n; void *less = realloc(t->samples, MAX(1, 1ul << (64 - __builtin_clzl(MAX(t->count, 1)))) * sizeof *t->samples); if (less) t->samples = less; } if (i < 2) first[i++] = n; }
}
- (void)jump:(double)to {
    at = to; double have = -INFINITY, end = INFINITY; for (SOWMovieTrack *t in movie->tracks) { if (!t->count) { have = INFINITY; break; } SOWSample *a = &t->samples[0]; have = MAX(have, (double)(a->decode + a->shift) / HZ); end = MIN(end, (double)t->next / HZ); }
    for (int i = 0; i < 2; i++) { SOWLane *l = lanes[i]; if (l && l->busy) for (SOWSegment *x in l->segments) if (x->number == l->next) end = MAX(end, lanes[1] ? end : x->start + x->length); }  // it is on its way
    if (to >= have - 0.1 && to < end) return;
    turn++; [chunks removeAllObjects]; cutting = NO; for (SOWMovieTrack *t in movie->tracks) t->count = 0, t->next = 0; whole = NO; for (int i = 0; i < 2; i++) { SOWLane *l = lanes[i]; if (l) l->busy = l->whole = NO, l->failures = 0, [self aim:l at:to]; } [self pump];
}
- (CMTimeRange)loaded {
    double a = -INFINITY, b = INFINITY; for (SOWMovieTrack *t in movie->tracks) { if (!t->count) return kCMTimeRangeZero; a = MAX(a, (double)(t->samples[0].decode + t->samples[0].shift) / HZ); b = MIN(b, (double)t->next / HZ); } if (!(b > a)) return kCMTimeRangeZero; if (a < 0.15) a = 0; if (whole && !live && movie->length - b < 0.5) b = movie->length;
    return CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds(a, HZ), CMTimeMakeWithSeconds(b, HZ));
}
@end
