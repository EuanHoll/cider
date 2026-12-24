// See mp4.h.
#import "mp4.h"
#import "protected.h"
#import <AVFoundation/AVFoundation.h>

BOOL SOWNextBox(SOWBox *in, SOWBox *out, uint32_t *type) {
    if (left(in) < 8) return NO;
    const uint8_t *start = in->p;
    uint64_t n = take(in, 4);
    *type = (uint32_t)take(in, 4);
    if (n == 1)
        n = take(in, 8);
    else if (!n)
        n = in->end - start;
    if (n < (uint64_t)(in->p - start) || n > (uint64_t)(in->end - start)) return NO;
    *out = (SOWBox){in->p, start + n};
    in->p = start + n;
    return YES;
}

BOOL SOWFindBox(SOWBox in, SOWBox *out, uint32_t type) {
    uint32_t t;
    while (SOWNextBox(&in, out, &t))
        if (t == type) return YES;
    return NO;
}

static BOOL dig(SOWBox in, SOWBox *out, const uint32_t *path) {
    for (*out = in; *path; path++)
        if (!SOWFindBox(*out, out, *path)) return NO;
    return YES;
}

#define DIG(in, out, ...) dig(in, out, (const uint32_t[]){__VA_ARGS__, 0})

static uint32_t version(SOWBox *b) { return (uint32_t)take(b, 4) >> 24; }

// So that a place plus a size never wraps round, which would pass every check
static uint64_t place(uint64_t at) { return MIN(at, 1ull << 60); }

#pragma mark Tracks

// How a protected track is encrypted. Its entry has the name of the real one in it, which `type` becomes.
static BOOL guard(SOWMovieTrack *t, SOWBox e, uint32_t *type) {
    BOOL found = NO;
    skip(&e, t->video ? 78 : 28);
    SOWBox all = e, s, b;
    uint32_t n;
    while (SOWNextBox(&all, &s, &n)) {
        if (n == 'sinf') {
            uint32_t scheme = 0;
            if (SOWFindBox(s, &b, 'frma')) *type = (uint32_t)take(&b, 4);
            if (SOWFindBox(s, &b, 'schm')) {
                skip(&b, 4);
                scheme = (uint32_t)take(&b, 4);
            }
            if (!DIG(s, &b, 'schi', 'tenc')) continue;
            if (scheme != 'cenc' && scheme != 'cbcs' && scheme != 'piff') {
                LOG("protected with %.4s, which nothing here plays", (char *)&(uint32_t){CFSwapInt32(scheme)});
                continue;
            }
            struct film_sample g = {FILM_MARK};
            int v = version(&b);
            skip(&b, 1);
            int p = (int)take(&b, 1);
            if (v) {
                g.crypt = p >> 4;
                g.skip = p & 15;
            }
            t->guarded = take(&b, 1) != 0;
            g.iv_size = (uint32_t)take(&b, 1);
            if (left(&b) < 16) continue;
            memcpy(g.kid, b.p, 16);
            skip(&b, 16);
            // << 8: the same one for all samples
            if (scheme == 'cbcs') g.flags |= FILM_CBCS;
            if (t->guarded && !g.iv_size) {
                size_t c = take(&b, 1);
                if (c > 16 || left(&b) < c) continue;
                memcpy(g.iv, b.p, c);
                g.iv_size = (uint32_t)c << 8;
            } else if (g.iv_size > 16) {
                continue;
            }
            t->guard = g;
            found = YES;
        }
    }
    return found;
}

static NSData *rest(SOWBox b) { return [NSData dataWithBytes:b.p length:left(&b)]; }

static uint32_t bits(const uint8_t *p, size_t n, size_t *at, int count) {
    uint32_t v = 0;
    while (count--) {
        v = v << 1 | (*at < n * 8 ? p[*at / 8] >> (7 - *at % 8) & 1 : 0);
        ++*at;
    }
    return v;
}

// The descriptors in 'esds': what kind of sound, and for AAC its AudioSpecificConfig.
static BOOL descriptors(SOWBox b, AudioStreamBasicDescription *a, NSData **setup) {
    int kind = 0;
    while (left(&b) > 1) {
        int tag = (int)take(&b, 1);
        size_t n = 0;
        for (int i = 0; i < 4; i++) {
            int c = (int)take(&b, 1);
            n = n << 7 | (c & 127);
            if (!(c & 128)) break;
        }
        if (tag == 3) {
            skip(&b, 2);
            int f = (int)take(&b, 1);
            if (f & 128) skip(&b, 2);
            if (f & 64) skip(&b, take(&b, 1));
            if (f & 32) skip(&b, 2);
        } else if (tag == 4) {
            kind = (int)take(&b, 1);
            skip(&b, 12);
        } else if (tag == 5) {
            static const int rates[16] = {96000, 88200, 64000, 48000, 44100, 32000, 24000,
                                          22050, 16000, 12000, 11025, 8000,  7350},
                             channels[8] = {0, 1, 2, 3, 4, 5, 6, 8};
            n = MIN(n, left(&b));
            *setup = [NSData dataWithBytes:b.p length:n];
            size_t at = 0;
            int type = bits(b.p, n, &at, 5);
            if (type == 31) type = 32 + bits(b.p, n, &at, 6);
            int r = bits(b.p, n, &at, 4), rate = r == 15 ? bits(b.p, n, &at, 24) : rates[r],
                c = channels[bits(b.p, n, &at, 4) & 7];
            if (type == 5 || type == 29) {
                r = bits(b.p, n, &at, 4);
                rate = r == 15 ? bits(b.p, n, &at, 24) : rates[r];
                a->mFormatID = type == 5 ? kAudioFormatMPEG4AAC_HE : kAudioFormatMPEG4AAC_HE_V2;
                a->mFramesPerPacket = 2048;
                if (type == 29) c = 2;
            }
            if (rate) a->mSampleRate = rate;
            if (c) a->mChannelsPerFrame = c;
            skip(&b, n);
        } else {
            skip(&b, n);
        }
    }
    if (kind == 0x69 || kind == 0x6b) {
        a->mFormatID = kAudioFormatMPEGLayer3;
        a->mFramesPerPacket = a->mSampleRate < 32000 ? 576 : 1152;
    }
    return kind == 0x40 || (kind >= 0x66 && kind <= 0x69) || kind == 0x6b;
}

NSData *SOWSoundSetup(const void *cookie, size_t n) {
    NSData *d = nil;
    AudioStreamBasicDescription a = {0};
    descriptors((SOWBox){cookie, (const uint8_t *)cookie + n}, &a, &d);
    return d;
}

static CMFormatDescriptionRef sound(SOWMovieTrack *t, SOWBox e, uint32_t type, BOOL protected) {
    NSData *setup = nil;
    skip(&e, 8);
    int layout = (int)take(&e, 2);
    skip(&e, 6);
    AudioStreamBasicDescription a = {0};
    a.mChannelsPerFrame = (UInt32)take(&e, 2);
    skip(&e, 6);
    a.mSampleRate = take(&e, 4) >> 16;
    skip(&e, layout == 1 ? 16 : layout == 2 ? 36 : 0);
    SOWBox c, wave;
    if (SOWFindBox(e, &wave, 'wave')) e = wave;
    NSMutableData *cookie = nil;
    CMFormatDescriptionRef f = NULL;
    if (type == 'mp4a' && SOWFindBox(e, &c, 'esds')) {
        skip(&c, 4);
        a.mFormatID = kAudioFormatMPEG4AAC;
        a.mFramesPerPacket = 1024;
        if (!descriptors(c, &a, &setup)) return NULL;
        if (a.mFormatID != kAudioFormatMPEGLayer3) cookie = [[rest(c) mutableCopy] autorelease];
    } else if (type == '.mp3') {
        a.mFormatID = kAudioFormatMPEGLayer3;
        a.mFramesPerPacket = a.mSampleRate < 32000 ? 576 : 1152;
    } else if (type == 'Opus' && SOWFindBox(e, &c, 'dOps') &&
               left(&c) >= 11) { // the same fields as in Ogg's header, which the decoder wants, but the other way round
        const uint8_t *p = c.p;
        a.mChannelsPerFrame = p[1];
        uint8_t h[19] = {'O',  'p',  'u',  's',  'H',  'e',  'a',  'd',  1,    p[1],
                         p[3], p[2], p[7], p[6], p[5], p[4], p[9], p[8], p[10]};
        cookie = [NSMutableData dataWithBytes:h length:19];
        if (p[10]) [cookie appendBytes:p + 11 length:left(&c) - 11];
        a.mFormatID = kAudioFormatOpus;
        a.mSampleRate = 48000;
        a.mFramesPerPacket = 960;
    } else if (type == 'fLaC' && SOWFindBox(e, &c, 'dfLa') && left(&c) >= 42) {
        const uint8_t *p = c.p + 8;
        a.mFormatID = kAudioFormatFLAC;
        a.mFramesPerPacket = p[2] << 8 | p[3];
        a.mSampleRate = p[10] << 12 | p[11] << 4 | p[12] >> 4;
        a.mChannelsPerFrame = (p[12] >> 1 & 7) + 1;
        cookie = [NSMutableData dataWithBytes:"fLaC" length:4];
        [cookie appendBytes:c.p + 4 length:left(&c) - 4];
    } else {
        return NULL;
    }
    if (!a.mSampleRate || !a.mChannelsPerFrame || (protected && !setup.length)) return NULL;
    AudioChannelLayout l = {a.mChannelsPerFrame == 1   ? kAudioChannelLayoutTag_Mono
                            : a.mChannelsPerFrame == 2 ? kAudioChannelLayoutTag_Stereo
                            : a.mChannelsPerFrame == 6
                                ? kAudioChannelLayoutTag_AAC_5_1
                                : (kAudioChannelLayoutTag_DiscreteInOrder | a.mChannelsPerFrame)};
    CMAudioFormatDescriptionCreate(NULL, &a, sizeof l, &l, cookie.length, cookie.bytes,
                                   protected ? (CFDictionaryRef)
                                                   @{SOWProtected : @YES}
                                             : NULL,
                                   &f);
    return f;
}

static CMFormatDescriptionRef picture(SOWMovieTrack *t, SOWBox e, uint32_t type, BOOL protected) {
    skip(&e, 24);
    int w = (int)take(&e, 2), h = (int)take(&e, 2);
    skip(&e, 50);
    SOWBox c;
    NSMutableDictionary *x = [NSMutableDictionary dictionary];
    CMFormatDescriptionRef f = NULL;

    static const struct {
        uint32_t entry, codec, setup;
        NSString *name;
    } known[] = {{'avc1', 'avc1', 'avcC', @"avcC"}, {'avc3', 'avc1', 'avcC', @"avcC"},
                 {'hvc1', 'hvc1', 'hvcC', @"hvcC"}, {'hev1', 'hvc1', 'hvcC', @"hvcC"},
                 {'vp09', 'vp09', 'vpcC', @"vpcC"}, {'av01', 'av01', 'av1C', @"av1C"}};

    for (int i = 0; i < 6; i++) {
        if (known[i].entry == type && w && h && SOWFindBox(e, &c, known[i].setup)) {
            x[(id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = @{known[i].name : rest(c)};
            if (protected) {
                if (i > 3) return NULL;
                x[SOWProtected] = @YES;
            }
            if (SOWFindBox(e, &c, 'pasp') && left(&c) >= 8) {
                uint32_t a = (uint32_t)take(&c, 4), b = (uint32_t)take(&c, 4);
                if (a && b && a != b) {
                    x[(id)kCVImageBufferPixelAspectRatioKey] = @{
                        (id)kCVImageBufferPixelAspectRatioHorizontalSpacingKey : @(a),
                        (id)kCVImageBufferPixelAspectRatioVerticalSpacingKey : @(b)
                    };
                }
            }
            CMVideoFormatDescriptionCreate(NULL, known[i].codec, w, h, (CFDictionaryRef)x, &f);
        }
    }
    return f;
}

// The whole file's samples, from the five tables that describe them.
static void tables(SOWMovieTrack *t, SOWBox stbl) {
    SOWBox size, chunk, per, times, shifts, keys, c;
    if (!SOWFindBox(stbl, &size, 'stsz') || !SOWFindBox(stbl, &per, 'stsc') || !SOWFindBox(stbl, &times, 'stts'))
        return;
    BOOL wide = SOWFindBox(stbl, &chunk, 'co64');
    if (!wide && !SOWFindBox(stbl, &chunk, 'stco')) return;
    skip(&size, 4);
    uint32_t same = (uint32_t)take(&size, 4), n = (uint32_t)take(&size, 4);
    if (!n || n > 20000000 || (!same && left(&size) / 4 < n)) return;
    SOWSample *s = calloc(n, sizeof *s);
    if (!s) return;
    skip(&chunk, 4);
    uint32_t chunks = (uint32_t)take(&chunk, 4), i = 0, k = 0;
    skip(&per, 4);
    uint32_t runs = (uint32_t)take(&per, 4);
    uint32_t from = (uint32_t)take(&per, 4), many = (uint32_t)take(&per, 4);
    skip(&per, 4);
    uint32_t nextFrom = --runs && left(&per) >= 12 ? (uint32_t)take(&per, 4) : UINT32_MAX;
    for (k = 1; k <= chunks && i < n && left(&chunk); k++) {
        if (k >= nextFrom) {
            many = (uint32_t)take(&per, 4);
            skip(&per, 4);
            nextFrom = --runs && left(&per) >= 12 ? (uint32_t)take(&per, 4) : UINT32_MAX;
        }
        uint64_t at = take(&chunk, wide ? 8 : 4);
        for (uint32_t j = 0; j < many && i < n; j++, i++) {
            s[i].at = place(at);
            s[i].size = same ?: (uint32_t)take(&size, 4);
            s[i].key = YES;
            at += s[i].size;
        }
    }
    n = i;
    int64_t now = 0;
    skip(&times, 4);
    uint32_t r = (uint32_t)take(&times, 4);
    i = 0;
    while (r-- && i < n && left(&times)) {
        uint32_t m = (uint32_t)take(&times, 4), d = (uint32_t)take(&times, 4);
        while (m-- && i < n) {
            s[i].decode = now;
            s[i].duration = d;
            now += d;
            i++;
        }
    }
    n = i;
    if (SOWFindBox(stbl, &shifts, 'ctts')) {
        skip(&shifts, 4);
        r = (uint32_t)take(&shifts, 4);
        i = 0;
        while (r-- && i < n && left(&shifts)) {
            uint32_t m = (uint32_t)take(&shifts, 4);
            int32_t d = (int32_t)take(&shifts, 4);
            while (m-- && i < n)
                s[i++].shift = d;
        }
    }
    if (SOWFindBox(stbl, &keys, 'stss')) {
        for (i = 0; i < n; i++)
            s[i].key = NO;
        skip(&keys, 4);
        r = (uint32_t)take(&keys, 4);
        while (r-- && left(&keys)) {
            i = (uint32_t)take(&keys, 4);
            if (i && i <= n) s[i - 1].key = YES;
        }
    }
    t->samples = s;
    t->count = n;
    t->next = now;
}

@implementation SOWMovieTrack

- (void)dealloc {
    if (format) CFRelease(format);
    free(samples);
    [language release];
    [formats release];
    [groups release];
    [super dealloc];
}

- (CMPersistentTrackID)trackID {
    return number;
}

- (NSString *)mediaType {
    return video ? AVMediaTypeVideo : AVMediaTypeAudio;
}

- (NSArray *)formatDescriptions {
    return format ? @[ (id)format ] : @[];
}

- (CGSize)naturalSize {
    return size;
}

- (CGAffineTransform)preferredTransform {
    return turn;
}

- (NSString *)languageCode {
    return language;
}

- (NSString *)extendedLanguageTag {
    return nil;
}

- (NSArray *)commonMetadata {
    return @[];
}

- (NSArray *)metadata {
    return @[];
}

- (id)asset {
    return asset;
}

- (BOOL)isEnabled {
    return YES;
}

- (BOOL)isPlayable {
    return YES;
}

- (BOOL)isDecodable {
    return YES;
}

- (BOOL)hasMediaCharacteristic:(NSString *)c {
    return [c isEqual:video ? AVMediaCharacteristicVisual : AVMediaCharacteristicAudible];
}

- (void)loadValuesAsynchronouslyForKeys:(NSArray *)k completionHandler:(void (^)(void))done {
    if (done) dispatch_async(dispatch_get_global_queue(0, 0), done);
}

- (AVKeyValueStatus)statusOfValueForKey:(NSString *)k error:(NSError **)e {
    if (e) *e = nil;
    return AVKeyValueStatusLoaded;
}

- (float)nominalFrameRate {
    return count > 1 && next ? (float)((double)count * scale / next) : 0;
}

- (float)estimatedDataRate {
    double n = 0;
    for (size_t i = 0; i < count; i++)
        n += samples[i].size;
    return next ? (float)(n * 8 * scale / next) : 0;
}

- (int32_t)naturalTimeScale {
    return scale;
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)s {
    NSMethodSignature *m = [super methodSignatureForSelector:s];
    if (!m) {
        LOG("track: %s is missing", sel_getName(s));
        m = [NSMethodSignature signatureWithObjCTypes:"@@:@@@@"];
    }
    return m;
}

- (void)forwardInvocation:(NSInvocation *)i {
    id none = nil;
    [i setReturnValue:&none];
}

@end

@implementation SOWMovie

- (void)dealloc {
    for (SOWMovieTrack *t in tracks)
        t->asset = nil;
    [tracks release];
    [guards release];
    [super dealloc];
}

- (NSArray *)tracks {
    return tracks;
}

- (CMTime)duration {
    return isinf(length) ? kCMTimePositiveInfinity : CMTimeMakeWithSeconds(length, 90000);
}

- (CMTime)overallDurationHint {
    return self.duration;
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)s {
    NSMethodSignature *m = [super methodSignatureForSelector:s];
    if (!m) {
        LOG("asset: %s is missing", sel_getName(s));
        m = [NSMethodSignature signatureWithObjCTypes:"@@:@@@@"];
    }
    return m;
}

- (void)forwardInvocation:(NSInvocation *)i {
    id none = nil;
    [i setReturnValue:&none];
}

@end

static SOWMovieTrack *track(SOWBox trak, SOWMovie *m, uint32_t movieScale) {
    SOWBox b, e, stbl;
    uint32_t type;
    SOWMovieTrack *t = [[SOWMovieTrack new] autorelease];
    t->asset = m;
    t->turn = CGAffineTransformIdentity;
    if (!SOWFindBox(trak, &b, 'tkhd')) return nil;
    int v = version(&b);
    skip(&b, v ? 16 : 8);
    t->number = (uint32_t)take(&b, 4);
    skip(&b, (v ? 12 : 8) + 16);
    double a[9];
    for (int i = 0; i < 9; i++)
        a[i] = (int32_t)take(&b, 4) / 65536.0;
    t->turn = CGAffineTransformMake(a[0], a[1], a[3], a[4], a[6], a[7]);
    if (!(a[0] * a[4] - a[1] * a[3])) t->turn = CGAffineTransformIdentity;
    if (!DIG(trak, &b, 'mdia', 'mdhd')) return nil;
    v = version(&b);
    skip(&b, v ? 16 : 8);
    t->scale = (uint32_t)take(&b, 4);
    uint64_t n = take(&b, v ? 8 : 4);
    uint32_t l = (uint32_t)take(&b, 2);
    if (!t->number || !t->scale) return nil;
    t->length = (double)n / t->scale;
    if (l && l != 0x55c4 && l < 0x7fff) {
        t->language =
            [[NSString alloc] initWithFormat:@"%c%c%c", (l >> 10 & 31) + 96, (l >> 5 & 31) + 96, (l & 31) + 96];
    }
    if (!DIG(trak, &b, 'mdia', 'hdlr')) return nil;
    skip(&b, 8);
    type = (uint32_t)take(&b, 4);
    if (type != 'vide' && type != 'soun') return nil;
    t->video = type == 'vide';
    if (!DIG(trak, &stbl, 'mdia', 'minf', 'stbl') || !SOWFindBox(stbl, &b, 'stsd')) return nil;
    skip(&b, 8);
    SOWBox all = b;
    BOOL any = NO;
    while (SOWNextBox(&all, &e, &type))
        any |= type == 'encv' || type == 'enca';
    if (any) m->protected = YES;
    struct film_sample sure = {0};
    BOOL guarded = NO;
    // All of a protected track goes the protected way, also what is open
    while (t->entryCount < 8 && SOWNextBox(&b, &e, &type)) {
        uint32_t i = t->entryCount++;
        t->guard = (struct film_sample){FILM_MARK};
        t->guarded = NO;
        if ((type == 'encv' || type == 'enca') && !guard(t, e, &type)) continue;
        CMFormatDescriptionRef f = t->video ? picture(t, e, type, any) : sound(t, e, type, any);
        if (!f) {
            LOG("no decoder for %.4s", (char *)&(uint32_t){CFSwapInt32(type)});
            continue;
        }
        if (!t->formats) t->formats = [NSMutableArray new];
        NSUInteger k = 0;
        while (k < t->formats.count && !CMFormatDescriptionEqual((CMFormatDescriptionRef)t->formats[k], f))
            k++;
        if (k == t->formats.count) [t->formats addObject:(id)f];
        t->entries[i].format = k;
        t->entries[i].guard = t->guard;
        t->entries[i].guarded = t->guarded;
        if (any && (!sure.mark || (t->guarded && !guarded))) {
            sure = t->guard;
            guarded = t->guarded;
        }
        if (t->format)
            CFRelease(f);
        else
            t->format = f;
    }
    t->guard = sure;
    t->guarded = guarded;
    if (!t->format) return nil;
    if (t->formats.count < 2) {
        [t->formats release];
        t->formats = nil;
    }
    if (t->video) {
        CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(t->format);
        t->size = CGSizeMake(d.width, d.height);
    }
    // Where in the track the film starts; WebKit itself looks after a pause before it
    if (DIG(trak, &b, 'edts', 'elst')) {
        v = version(&b);
        uint32_t c = (uint32_t)take(&b, 4);
        while (c-- && left(&b) >= 12) {
            take(&b, v ? 8 : 4);
            int64_t at = v ? (int64_t)take(&b, 8) : (int32_t)take(&b, 4);
            skip(&b, 4);
            if (at >= 0) {
                t->start = at;
                break;
            }
        }
    }
    if (SOWFindBox(stbl, &b, 'sgpd')) t->groups = [rest(b) retain];
    tables(t, stbl);
    return t;
}

SOWMovie *SOWReadMovie(SOWBox moov) {
    SOWMovie *m = [[SOWMovie new] autorelease];
    m->tracks = [NSMutableArray new];
    SOWBox b, c = moov, x;
    uint32_t type, scale = 0;
    m->length = INFINITY;
    if (SOWFindBox(moov, &b, 'mvhd')) {
        int v = version(&b);
        skip(&b, v ? 16 : 8);
        scale = (uint32_t)take(&b, 4);
        uint64_t d = take(&b, v ? 8 : 4);
        if (scale && d && d != (v ? UINT64_MAX : UINT32_MAX)) m->length = (double)d / scale;
    }
    while (SOWNextBox(&c, &b, &type)) {
        if (type == 'trak') {
            SOWMovieTrack *t = track(b, m, scale);
            if (t) [m->tracks addObject:t];
        }
    }
    if (SOWFindBox(moov, &x, 'mvex')) {
        m->fragmented = YES;
        if (SOWFindBox(x, &b, 'mehd')) {
            int v = version(&b);
            uint64_t d = take(&b, v ? 8 : 4);
            if (scale && d) m->length = (double)d / scale;
        }
        while (SOWNextBox(&x, &b, &type)) {
            if (type == 'trex') {
                skip(&b, 4);
                uint32_t n = (uint32_t)take(&b, 4), i = (uint32_t)take(&b, 4);
                uint32_t d = (uint32_t)take(&b, 4), s = (uint32_t)take(&b, 4), f = (uint32_t)take(&b, 4);
                for (SOWMovieTrack *t in m->tracks) {
                    if (t->number == n) {
                        t->usualEntry = i ? i - 1 : 0;
                        t->usualDuration = d;
                        t->usualSize = s;
                        t->usualFlags = f;
                    }
                }
            }
        }
    }
    return m->tracks.count ? m : nil;
}

#pragma mark Samples

CMSampleBufferRef SOWNewSample(SOWMovieTrack *t, const SOWSample *s, const void *bytes) {
    CMFormatDescriptionRef f = s->format < t->formats.count ? (CMFormatDescriptionRef)t->formats[s->format] : t->format;
    struct film_sample plain = {FILM_MARK};
    const void *head = NULL;
    size_t h = 0;
    // What a decoder needs to know goes in front of the bytes
    if (CMFormatDescriptionGetExtension(f, (CFStringRef)SOWProtected)) {
        NSData *g = ((SOWMovie *)t->asset)->guards;
        const struct film_sample *x = &plain;
        if (s->guard && s->guard - 1 + sizeof *x <= g.length)
            x = (void *)((char *)g.bytes + s->guard - 1);
        else if (t->guarded)
            return NULL;
        head = x;
        h = sizeof *x + x->parts * sizeof(struct film_part);
    }
    size_t n = s->size + h;
    char *copy = malloc(MAX(n, 1));
    if (!copy) return NULL;
    if (h) {
        memcpy(copy, head, h);
        if (t->guarded || t->guard.mark) ((struct film_sample *)copy)->flags |= FILM_GUARDED;
        if (s->key) ((struct film_sample *)copy)->flags |= FILM_KEY;
    }
    memcpy(copy + h, bytes, s->size);
    CMBlockBufferRef b = NULL;
    CMSampleBufferRef r = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(NULL, copy, n, kCFAllocatorMalloc, NULL, 0, n, 0, &b)) {
        free(copy);
        return NULL;
    }
    int64_t d = s->decode - t->start;
    CMSampleTimingInfo i = {CMTimeMake(s->duration, t->scale), CMTimeMake(d + s->shift, t->scale),
                            CMTimeMake(d, t->scale)};
    CMSampleBufferCreate(NULL, b, true, NULL, NULL, f, 1, 1, &i, 1, &n, &r);
    CFRelease(b);
    if (r && t->video) {
        CFArrayRef a = CMSampleBufferGetSampleAttachmentsArray(r, true);
        if (a && CFArrayGetCount(a)) {
            NSMutableDictionary *x = (id)CFArrayGetValueAtIndex(a, 0);
            if (!s->key) x[(id)kCMSampleAttachmentKey_NotSync] = @YES;
            x[@"DependsOnOthers"] = @(!s->key);
        }
    }
    return r;
}

// The samples of one 'traf' of a protected track: how each is encrypted ('senc', or its older form in a 'uuid' box),
// with another key for some of them ('sbgp', 'sgpd').
static void guards(SOWMovie *movie, SOWMovieTrack *t, uint32_t entry, SOWBox traf, SOWPending *due, size_t count) {
    if (!movie->guards) movie->guards = [NSMutableData new];
    NSMutableData *to = movie->guards;
    static const uint8_t old[16] = {0xa2, 0x39, 0x4f, 0x52, 0x5a, 0x9b, 0x4f, 0x14,
                                    0xa2, 0x44, 0x6c, 0x42, 0x7c, 0x64, 0x8d, 0xf4};
    SOWBox b, in = traf, senc = {0}, runs = {0}, own = {0};
    uint32_t type;
    while (SOWNextBox(&in, &b, &type)) {
        if (type == 'senc') {
            senc = b;
        } else if (type == 'uuid' && left(&b) > 16 && !memcmp(b.p, old, 16)) {
            skip(&b, 16);
            if (!senc.p) senc = b;
        } else if (type == 'sbgp') {
            SOWBox c = b;
            skip(&c, 4);
            if (take(&c, 4) == 'seig') runs = b;
        } else if (type == 'sgpd') {
            SOWBox c = b;
            skip(&c, 4);
            if (take(&c, 4) == 'seig') own = b;
        }
    }
    uint32_t flags = 0, n = 0, run = 0, group = 0, runsLeft = 0;
    if (senc.p) {
        flags = (uint32_t)take(&senc, 4);
        if (flags & 1) skip(&senc, 20);
        n = (uint32_t)take(&senc, 4);
    }
    if (runs.p) {
        int v = version(&runs);
        skip(&runs, v ? 8 : 4);
        runsLeft = (uint32_t)take(&runs, 4);
    }
    for (size_t i = 0; i < count; i++) {
        struct film_sample g = t->entries[entry].guard;
        BOOL guarded = t->entries[entry].guarded;
        while (!run && runsLeft) {
            runsLeft--;
            run = (uint32_t)take(&runs, 4);
            group = (uint32_t)take(&runs, 4);
        }
        if (run)
            run--;
        else
            group = 0;
        if (group) {
            SOWBox d = own;
            if (group > 0x10000)
                group -= 0x10000;
            else
                d = (SOWBox){t->groups.bytes, (uint8_t *)t->groups.bytes + t->groups.length};
            int v = version(&d);
            uint32_t kind = (uint32_t)take(&d, 4), size = v == 1 ? (uint32_t)take(&d, 4) : 0;
            if (v > 1) skip(&d, 4);
            uint32_t many = (uint32_t)take(&d, 4), k = group;
            if (kind == 'seig' && group <= many && v) {
                while (--k && left(&d)) {
                    uint32_t s = size ?: (uint32_t)take(&d, 4);
                    skip(&d, s);
                }
                if (!size) skip(&d, 4);
                skip(&d, 1);
                int p = (int)take(&d, 1);
                guarded = take(&d, 1) != 0;
                g.iv_size = (uint32_t)take(&d, 1);
                if (left(&d) < 16) return;
                g.crypt = p >> 4;
                g.skip = p & 15;
                memcpy(g.kid, d.p, 16);
                skip(&d, 16);
                if (guarded && !g.iv_size) {
                    size_t c = take(&d, 1);
                    if (c > 16 || left(&d) < c) return;
                    memcpy(g.iv, d.p, c);
                    g.iv_size = (uint32_t)c << 8;
                }
            }
        }
        // Open, but the player has to know from the start which key comes later
        if (!guarded) {
            static const uint8_t none[16];
            if (!memcmp(g.kid, none, 16)) memcpy(g.kid, t->guard.kid, 16);
        }
        BOOL same = g.iv_size >> 8 != 0;
        g.iv_size = same ? g.iv_size >> 8 : g.iv_size;
        if (guarded) g.flags |= FILM_ENCRYPTED;
        NSUInteger at = to.length;
        SOWBox parts = {0};
        if (g.iv_size > 16) return;
        if (i < n) {
            if (!same && g.iv_size) {
                if (left(&senc) < g.iv_size) return;
                memcpy(g.iv, senc.p, g.iv_size);
                skip(&senc, g.iv_size);
            }
            if (flags & 2) {
                g.parts = (uint32_t)take(&senc, 2);
                if (left(&senc) / 6 < g.parts) return;
                parts = senc;
                skip(&senc, g.parts * 6);
            }
        } else if (guarded && !same) {
            static BOOL told;
            if (!told) {
                told = YES;
                LOG("a protected sample without its 'senc'");
            }
            continue;
        }
        if (at > 256 << 20) return;
        [to appendBytes:&g length:sizeof g];
        uint64_t sum = 0;
        for (uint32_t k = 0; k < g.parts; k++) {
            struct film_part p = {(uint32_t)take(&parts, 2), (uint32_t)take(&parts, 4)};
            sum += (uint64_t)p.clear + p.encrypted;
            [to appendBytes:&p length:sizeof p];
        }
        if (g.parts && sum != due[i].s.size) {
            [to setLength:at];
            continue;
        }
        due[i].s.guard = (uint32_t)at + 1;
    }
}

static int byPlace(const void *a, const void *b) {
    uint64_t x = ((SOWPending *)a)->s.at, y = ((SOWPending *)b)->s.at;
    return x < y ? -1 : x > y;
}

size_t SOWReadFragment(SOWMovie *movie, SOWBox moof, uint64_t start, SOWPending **list, size_t *room) {
    SOWBox traf, b, in;
    uint32_t type;
    uint64_t after = start;
    size_t count = 0;
    SOWPending *due = *list;
    BOOL ordered = YES;
    [movie->guards setLength:0];
    while (SOWNextBox(&moof, &traf, &type)) {
        if (type != 'traf' || !SOWFindBox(traf, &b, 'tfhd')) continue;
        uint32_t f = (uint32_t)take(&b, 4) & 0xffffff, number = (uint32_t)take(&b, 4);
        SOWMovieTrack *t = nil;
        for (SOWMovieTrack *x in movie->tracks)
            if (x->number == number) t = x;
        if (!t) continue;
        uint64_t from = f & 1 ? take(&b, 8) : f & 0x20000 ? start : after;
        uint32_t entry = t->usualEntry;
        if (f & 2) {
            entry = (uint32_t)take(&b, 4);
            if (entry) entry--;
        }
        if (entry >= t->entryCount) entry = 0;
        uint32_t duration = f & 8 ? (uint32_t)take(&b, 4) : t->usualDuration,
                 size = f & 0x10 ? (uint32_t)take(&b, 4) : t->usualSize,
                 flags = f & 0x20 ? (uint32_t)take(&b, 4) : t->usualFlags;
        int64_t now = t->next;
        if (SOWFindBox(traf, &b, 'tfdt')) {
            uint32_t v = (uint32_t)take(&b, 4) >> 24;
            now = (int64_t)take(&b, v ? 8 : 4);
        }
        uint64_t at = from;
        in = traf;
        size_t before = count;
        while (SOWNextBox(&in, &b, &type)) {
            if (type != 'trun') continue;
            uint32_t r = (uint32_t)take(&b, 4);
            BOOL signedShift = r >> 24;
            uint32_t n = (uint32_t)take(&b, 4), first = flags;
            if (r & 1) at = from + (int32_t)take(&b, 4);
            if (r & 4) first = (uint32_t)take(&b, 4);
            int each = ((r >> 8 & 1) + (r >> 9 & 1) + (r >> 10 & 1) + (r >> 11 & 1)) * 4;
            if (count + n > 1 << 22 || (each ? left(&b) / each < n : n > 1 << 20)) {
                LOG("a run of samples is too short, or there are too many");
                break;
            }
            if (count + n > *room) {
                SOWPending *more = realloc(due, (count + n) * 2 * sizeof *due);
                if (!more) return 0;
                *list = due = more;
                *room = (count + n) * 2;
            }
            for (uint32_t i = 0; i < n; i++) {
                SOWPending *p = &due[count++];
                p->t = t;
                SOWSample *s = &p->s;
                s->guard = 0;
                s->format = t->entries[entry].format;
                s->at = place(at);
                s->decode = now;
                s->duration = r & 0x100 ? (uint32_t)take(&b, 4) : duration;
                s->size = r & 0x200 ? (uint32_t)take(&b, 4) : size;
                uint32_t k = r & 0x400 ? (uint32_t)take(&b, 4) : i ? flags : first;
                int64_t c = r & 0x800 ? (int64_t)take(&b, 4) : 0;
                s->shift = signedShift ? (int32_t)c : (int32_t)MIN(c, INT32_MAX);
                if (!signedShift && c > INT32_MAX) s->shift = (int32_t)(uint32_t)c;
                s->key = !(k & 0x10000);
                at += s->size;
                now += s->duration;
                if (count > 1 && s->at < due[count - 2].s.at) ordered = NO;
            }
        }
        t->next = now;
        after = at;
        if (t->guard.mark) guards(movie, t, entry, traf, due + before, count - before);
    }
    if (!ordered) qsort(due, count, sizeof *due, byPlace);
    return count;
}

#pragma mark Types

BOOL SOWCanPlay(NSString *full, BOOL streamed) {
    NSArray *parts = [full.lowercaseString componentsSeparatedByString:@";"];
    NSCharacterSet *junk = [NSCharacterSet characterSetWithCharactersInString:@" \"'"];
    NSString *type = [parts[0] stringByTrimmingCharactersInSet:junk];
    NSArray *types = streamed ? @[ @"video/mp4", @"audio/mp4", @"video/x-m4v", @"audio/x-m4a" ] : @[
        @"video/mp4", @"audio/mp4", @"video/x-m4v", @"audio/x-m4a", @"video/quicktime", @"audio/mpeg", @"audio/mp3",
        @"audio/x-mp3", @"audio/x-mpeg", @"audio/wav", @"audio/x-wav", @"audio/wave", @"audio/vnd.wave", @"audio/aac",
        @"audio/aacp", @"application/vnd.apple.mpegurl", @"application/x-mpegurl", @"audio/mpegurl", @"audio/x-mpegurl"
    ];
    if (![types containsObject:type]) return NO;
    // A page's question to Windows in its own words, as hexadecimal: "system\ntype", with Windows' "features" in the
    // type
    if ([full containsString:@"\"prdy.ask,"]) {
        NSString *h = [full componentsSeparatedByString:@","][1];
        NSMutableData *d = [NSMutableData data];
        for (NSUInteger i = 0; i + 1 < h.length; i += 2) {
            uint8_t b = strtoul([h substringWithRange:NSMakeRange(i, 2)].UTF8String, NULL, 16);
            [d appendBytes:&b length:1];
        }
        NSString *q = [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease];
        NSRange line = [q rangeOfString:@"\n"];
        if (!line.length) return NO;
        NSRange c = [q rangeOfString:@"codecs *= *(\"[^\"]*\"|'[^']*'|[^;]*)"
                             options:NSRegularExpressionSearch | NSCaseInsensitiveSearch];
        // Windows may know more kinds than ciderfilm.exe takes: H.264, HEVC and AAC
        if (c.length) {
            for (NSString *raw in [[q substringWithRange:c].lowercaseString componentsSeparatedByString:@","]) {
                NSString *k = [[raw componentsSeparatedByString:@"="].lastObject stringByTrimmingCharactersInSet:junk];
                BOOL ok =
                    !k.length || [k isEqual:@"mp4a"] ||
                    [@[ @"mp4a.40.2", @"mp4a.40.02", @"mp4a.40.5", @"mp4a.40.05", @"mp4a.40.29" ] containsObject:k];
                for (NSString *o in @[ @"avc1", @"avc3", @"hvc1", @"hev1" ])
                    ok |= [k hasPrefix:o];
                if (!ok) return NO;
            }
        }
        // WebKit asks the GPU process as well when the page's own has said no
        return [NSProcessInfo.processInfo.processName containsString:@"GPU"] ? NO : SOWFilmAsk(q);
    }
    // The page script's question whether Windows' PlayReady plays this
    int level = 0;
    NSRange tag = [full rangeOfString:@"prdy."];
    if (tag.length) {
        NSString *l = [full substringFromIndex:tag.location + 5];
        level = l.intValue;
    }
    for (NSString *p in parts) {
        NSString *q = [p stringByTrimmingCharactersInSet:junk];
        if (![q hasPrefix:@"codecs"]) continue;
        NSRange e = [q rangeOfString:@"="];
        if (!e.length) continue;
        for (NSString *raw in [[q substringFromIndex:e.location + 1] componentsSeparatedByString:@","]) {
            NSString *c = [raw stringByTrimmingCharactersInSet:junk];
            BOOL ok = NO;
            if (!c.length || (level && [c hasPrefix:@"prdy."])) continue;
            if (level && ![c hasPrefix:@"avc"] && ![c hasPrefix:@"hvc"] && ![c hasPrefix:@"hev"] &&
                ![c hasPrefix:@"mp4a.40"])
                return NO;
            for (NSString *k in @[ @"avc1", @"avc3", @"hvc1", @"hev1", @"vp09", @"av01" ])
                ok |= [c isEqual:k] || [c hasPrefix:[k stringByAppendingString:@"."]];
            for (NSString *k in @[
                     @"mp4a", @"mp4a.40", @"mp4a.40.2", @"mp4a.40.02", @"mp4a.40.5", @"mp4a.40.05", @"mp4a.40.29",
                     @"mp4a.67", @"mp4a.69", @"mp4a.6b", @"mp3", @"opus", @"flac"
                 ])
                ok |= [c isEqual:k];
            if ([c isEqual:@"1"] && [type hasSuffix:@"wav"]) ok = YES;
            if (!ok) return NO;
        }
    }
    if (level) {
        NSRegularExpression *r = [NSRegularExpression regularExpressionWithPattern:@",? *prdy\\.[0-9]+"
                                                                           options:0
                                                                             error:NULL];
        return SOWFilmCanPlay([r stringByReplacingMatchesInString:full
                                                          options:0
                                                            range:NSMakeRange(0, full.length)
                                                     withTemplate:@""],
                              level);
    }
    return YES;
}
