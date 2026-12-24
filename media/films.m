// <video src> and <audio src>: AVURLAsset, AVPlayerItem, AVPlayer and AVPlayerLayer for films and sounds on the web.
// Darling's own player opens local files only. This one reads MP4, MP3, AAC and WAV itself (mp4.m) and streams
// (hls.m), loads through WebKit's session (file.m) and shows and plays with the renderers and the clock that
// MediaSource uses too (renderers.m).
#import "films.h"

void onMain(void (^b)(void)) {
    if (pthread_main_np())
        b();
    else
        dispatch_async(dispatch_get_main_queue(), b);
}

static uint32_t big(const uint8_t *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }

static uint32_t little(const uint8_t *p) { return (uint32_t)p[3] << 24 | p[2] << 16 | p[1] << 8 | p[0]; }

#pragma mark Asset

@implementation SOWResourceLoader

- (void)dealloc {
    [file release];
    [super dealloc];
}

- (void)setDelegate:(id)d queue:(dispatch_queue_t)q {
}

- (void)setURLSession:(id)s {
    [file->session autorelease];
    file->session = [s retain];
}

- (id)URLSession {
    return file->session;
}

- (id)URLSessionDataDelegate {
    return file;
}

- (NSOperationQueue *)URLSessionDataDelegateQueue {
    static NSOperationQueue *q;
    static dispatch_once_t o;
    dispatch_once(&o, ^{
        q = [NSOperationQueue new];
        q.maxConcurrentOperationCount = 1;
    });
    return q;
}

MISSING("resource loader");

@end

@implementation SOWAsset

- (id)initWithURL:(NSURL *)u options:(NSDictionary *)o {
    if ((self = [super init])) {
        file = [[SOWFile alloc] initWithURL:u];
        loader = [SOWResourceLoader new];
        loader->file = [file retain];
        waiting = [NSMutableArray new];
    }
    return self;
}

- (void)dealloc {
    SOWFile *f = file;
    SOWStream *s = stream;
    dispatch_async(f->work, ^{
        [f close];
        [s release];
        [f release];
    });
    [loader release];
    [movie release];
    [error release];
    [waiting release];
    [first release];
    free(due);
    free(points);
    [super dealloc];
}

- (id)resourceLoader {
    return loader;
}

- (NSURL *)URL {
    return file->url;
}

- (NSURL *)resolvedURL {
    return file->final ?: file->url;
}

- (NSArray *)tracks {
    return state == 1 ? movie->tracks : @[];
}

- (NSArray *)tracksWithMediaType:(NSString *)t {
    NSMutableArray *a = [NSMutableArray array];
    for (SOWMovieTrack *x in self.tracks)
        if ([[x mediaType] isEqual:t]) [a addObject:x];
    return a;
}

- (NSArray *)tracksWithMediaCharacteristic:(NSString *)c {
    NSMutableArray *a = [NSMutableArray array];
    for (SOWMovieTrack *x in self.tracks)
        if ([x hasMediaCharacteristic:c]) [a addObject:x];
    return a;
}

- (CMTime)duration {
    return movie && !(stream && stream->live) ? [(AVAsset *)movie duration] : kCMTimeIndefinite;
}

- (CGSize)naturalSize {
    for (SOWMovieTrack *t in self.tracks)
        if (t->video) return t->size;
    return CGSizeZero;
}

- (CGAffineTransform)preferredTransform {
    return CGAffineTransformIdentity;
}

- (float)preferredVolume {
    return 1;
}

- (float)preferredRate {
    return 1;
}

- (BOOL)isPlayable {
    return state == 1;
}

- (BOOL)hasProtectedContent {
    return NO;
}

- (BOOL)providesPreciseDurationAndTiming {
    return NO;
}

- (NSArray *)variants {
    return @[];
}

- (NSArray *)availableChapterLocales {
    return @[];
}

- (NSArray *)commonMetadata {
    return @[];
}

- (NSArray *)metadata {
    return @[];
}

- (NSArray *)availableMetadataFormats {
    return @[];
}

- (NSArray *)availableMediaCharacteristicsWithMediaSelectionOptions {
    return @[];
}

- (id)mediaSelectionGroupForMediaCharacteristic:(NSString *)c {
    return nil;
}

- (NSArray *)chapterMetadataGroupsWithTitleLocale:(id)l containingItemsWithCommonKeys:(id)k {
    return @[];
}

- (id)valueForKey:(NSString *)k {
    return [k isEqual:@"playable"] ? @(self.isPlayable) : [super valueForKey:k];
}

- (long)statusOfValueForKey:(NSString *)k error:(NSError **)e {
    if (e) *e = state == 2 ? error : nil;
    return state == 1      ? AVKeyValueStatusLoaded
           : state == 2    ? AVKeyValueStatusFailed
           : waiting.count ? AVKeyValueStatusLoading
                           : AVKeyValueStatusUnknown;
}

- (void)loadValuesAsynchronouslyForKeys:(NSArray *)k completionHandler:(void (^)(void))done {
    done = [[done copy] autorelease];
    [self retain];
    dispatch_async(file->work, ^{
        @autoreleasepool {
            if (done) {
                if (state)
                    dispatch_async(dispatch_get_global_queue(0, 0), done);
                else
                    [waiting addObject:done];
            }
            if (!state && !file->news) {
                __block SOWAsset *me = self;
                file->news = [^{ [me probe]; } copy];
                [self probe];
            }
            [self release];
        }
    });
}

- (void)cancelLoading {
    [self retain];
    dispatch_async(file->work, ^{
        if (!state) {
            [file close];
            [self settle:3 error:nil];
        }
        [self release];
    });
}

- (void)settle:(int)s error:(NSError *)e {
    if (state) return;
    error = [e retain];
    state = s;
    LOG("film: %s, %lu tracks, %g s", s == 1 ? "ready" : "failed", movie ? (unsigned long)movie->tracks.count : 0,
        movie ? movie->length : 0);
    [file->news release];
    file->news = nil;
    // Our item, so that its size and tracks are out before WebKit hears of the film
    if (first) {
        first();
        [first release];
        first = nil;
    }
    for (void (^b)(void) in waiting)
        dispatch_async(dispatch_get_global_queue(0, 0), b);
    [waiting removeAllObjects];
}

- (void)refuse:(NSString *)why {
    LOG("film: %s", why.UTF8String);
    [self settle:2
           error:[NSError errorWithDomain:AVFoundationErrorDomain
                                     code:-11828
                                 userInfo:@{NSLocalizedDescriptionKey : why}]];
}

// Steps over one box. YES if that worked, NO if its bytes are still to come or it is the last.
- (BOOL)step {
    if (scan >= file->size) {
        whole = YES;
        return NO;
    }
    if (scan + 8 > file->size) {
        whole = YES;
        return NO;
    }
    size_t n = MIN(16, file->size - scan);
    const uint8_t *p = [file read:scan length:n].bytes;
    if (!p) {
        [file want:scan];
        return NO;
    }
    uint64_t size = big(p);
    uint32_t type = big(p + 4);
    size_t head = 8;
    if (size == 1 && n == 16) {
        size = (uint64_t)big(p + 8) << 32 | big(p + 12);
        head = 16;
    } else if (!size) {
        size = file->size - scan;
    }
    if (size < head || size > file->size - scan) {
        size = file->size - scan;
        if (type == 'moov' || type == 'moof') {
            whole = YES;
            return NO;
        }
    }
    if (type == 'moov' && !movie) {
        if (size > 256 << 20) {
            [self refuse:@"its index is too big"];
            return NO;
        }
        NSData *d = [file read:scan length:size];
        if (!d) {
            [file want:scan];
            return NO;
        }
        const uint8_t *b = d.bytes;
        SOWMovie *m = SOWReadMovie((SOWBox){b + head, b + size});
        if (!m || m->protected) {
            [self refuse:m ? @"it is protected" : @"nothing in it can be played"];
            return NO;
        }
        movie = [m retain];
        if (!m->fragmented) whole = YES;
    } else if (type == 'moof' && movie) {
        if (size > 64 << 20) {
            whole = YES;
            return NO;
        }
        NSData *d = [file read:scan length:size];
        if (!d) {
            [file want:scan];
            return NO;
        }
        const uint8_t *b = d.bytes;
        size_t c = SOWReadFragment(movie, (SOWBox){b + head, b + size}, scan, &due, &room);
        for (size_t i = 0; i < c; i++)
            [self add:due[i].s to:due[i].t];
    }
    scan += size;
    return YES;
}

- (void)add:(SOWSample)s to:(SOWMovieTrack *)t {
    if (!(t->count & (t->count - 1))) {
        SOWSample *more = realloc(t->samples, MAX(t->count * 2, 1) * sizeof s);
        if (!more) return;
        t->samples = more;
    }
    t->samples[t->count++] = s;
}

// How long a film in fragments is, if its header doesn't say, and where its parts are: from 'sidx' at the start or
// 'mfra' at the end. YES when done.
- (void)mark:(double)time at:(uint64_t)at {
    if (!(marks & (marks - 1))) {
        struct point *more = realloc(points, MAX(marks * 2, 1) * sizeof *points);
        if (!more) return;
        points = more;
    }
    points[marks++] = (struct point){time, at};
}

// The contents of the box at that place
- (NSData *)box:(uint64_t)at kind:(uint32_t)kind_ wait:(BOOL *)wait {
    if (at + 8 > file->size) return nil;
    NSData *d = [file read:at length:8];
    if (!d) {
        [file want:at];
        *wait = YES;
        return nil;
    }
    uint32_t n = big(d.bytes), t = big((uint8_t *)d.bytes + 4);
    if (t != kind_ || n < 8 || n > 16 << 20 || n > file->size - at) return nil;
    d = [file read:at + 8 length:n - 8];
    if (!d) {
        [file want:at];
        *wait = YES;
    }
    return d;
}

- (BOOL)measure {
    if (file->plain || file->size == UINT64_MAX || file->size < 64) return YES;
    BOOL wait = NO;
    NSData *d = [self box:scan kind:'sidx' wait:&wait];
    if (wait) return NO;
    if (d) {
        SOWBox b = {d.bytes, (uint8_t *)d.bytes + d.length};
        int v = (int)(take(&b, 4) >> 24);
        skip(&b, 4);
        double scale = take(&b, 4), at = take(&b, v ? 8 : 4) / MAX(scale, 1);
        uint64_t place = scan + 8 + d.length + take(&b, v ? 8 : 4);
        int n = (int)take(&b, 4) & 0xffff;
        if (!scale) return YES;
        while (n-- && left(&b) >= 12) {
            [self mark:at at:place];
            place += take(&b, 4) & 0x7fffffff;
            at += take(&b, 4) / scale;
            skip(&b, 4);
        }
        if (marks) movie->length = at;
        return YES;
    }
    d = [file read:file->size - 16 length:16];
    if (!d) {
        [file want:file->size - 16];
        return NO;
    }
    const uint8_t *p = d.bytes;
    uint32_t n = big(p + 12);
    if (big(p + 4) != 'mfro' || n < 24 || n > file->size) return YES;
    d = [self box:file->size - n kind:'mfra' wait:&wait];
    if (wait) return NO;
    if (!d) return YES;
    SOWBox all = {d.bytes, (uint8_t *)d.bytes + d.length}, b;
    uint32_t type;
    uint64_t last = 0;
    marks = 0;
    while (SOWNextBox(&all, &b, &type)) {
        if (type != 'tfra') continue;
        int v = (int)(take(&b, 4) >> 24);
        uint32_t number = (uint32_t)take(&b, 4), l = (uint32_t)take(&b, 4), c = (uint32_t)take(&b, 4),
                 rest = (l >> 4 & 3) + (l >> 2 & 3) + (l & 3) + 3;
        SOWMovieTrack *t = nil;
        for (SOWMovieTrack *x in movie->tracks)
            if (x->number == number) t = x;
        BOOL use = t && !marks;
        while (c-- && left(&b) >= (v ? 16 : 8)) {
            uint64_t time = take(&b, v ? 8 : 4), at = take(&b, v ? 8 : 4);
            skip(&b, rest);
            if (use) [self mark:((double)time - t->start) / t->scale at:at];
            last = MAX(last, at);
        }
    }
    d = [self box:last kind:'moof' wait:&wait];
    if (wait) {
        marks = 0;
        return NO;
    }
    if (!d) return YES;
    int64_t next[2] = {0};
    int i = 0;
    for (SOWMovieTrack *t in movie->tracks)
        if (i < 2) next[i++] = t->next;
    size_t c = SOWReadFragment(movie, (SOWBox){d.bytes, (uint8_t *)d.bytes + d.length}, last, &due, &room);
    double end = 0;
    for (size_t k = 0; k < c; k++)
        end = MAX(end, (double)(due[k].s.decode + due[k].s.duration - due[k].t->start) / due[k].t->scale);
    i = 0;
    for (SOWMovieTrack *t in movie->tracks)
        if (i < 2) t->next = next[i++];
    if (end > 0) movie->length = end;
    return YES;
}

// MP3 and AAC are one frame after the other, each with its length; there is no index.
static int frame(const uint8_t *p, int kind, int *rate, int *channels, int *samples, int *head) {
    if (p[0] != 0xff || (p[1] & 0xe0) != 0xe0) return 0;
    if (kind == ADTS) {
        static const int r[16] = {96000, 88200, 64000, 48000, 44100, 32000, 24000,
                                  22050, 16000, 12000, 11025, 8000,  7350};
        if ((p[1] & 0xf6) != 0xf0) return 0;
        *rate = r[p[2] >> 2 & 15];
        *channels = (p[2] & 1) << 2 | p[3] >> 6;
        *samples = 1024;
        *head = p[1] & 1 ? 7 : 9;
        int n = (p[3] & 3) << 11 | p[4] << 3 | p[5] >> 5;
        return *rate && n > *head ? n : 0;
    }
    static const short kbits[2][16] = {{0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320},
                                       {0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160}};
    static const int rates[3] = {44100, 48000, 32000};
    int v = p[1] >> 3 & 3, layer = p[1] >> 1 & 3, b = p[2] >> 4, r = p[2] >> 2 & 3;
    if (v == 1 || layer != 1 || !b || b == 15 || r == 3) return 0;
    BOOL low = v != 3;
    *rate = rates[r] >> (v == 3 ? 0 : v == 2 ? 1 : 2);
    *channels = p[3] >> 6 == 3 ? 1 : 2;
    *samples = low ? 576 : 1152;
    *head = 0;
    return *samples / 8 * kbits[low][b] * 1000 / *rate + (p[2] >> 1 & 1);
}

- (SOWMovieTrack *)onlySound:(AudioStreamBasicDescription)a cookie:(NSData *)c length:(double)l {
    SOWMovieTrack *t = [[SOWMovieTrack new] autorelease];
    t->number = 1;
    t->scale = a.mSampleRate;
    t->turn = CGAffineTransformIdentity;
    t->length = l;
    CMAudioFormatDescriptionCreate(NULL, &a, 0, NULL, c.length, c.bytes, NULL, &t->format);
    movie = [SOWMovie new];
    movie->tracks = [[NSMutableArray alloc] initWithObjects:t, nil];
    movie->length = l;
    t->asset = movie;
    return t;
}

// Adds the frames in the next 64 KB
- (BOOL)stepSound {
    size_t n = MIN(65536, file->size - scan);
    if (scan >= file->size || n < 10) {
        whole = YES;
        return NO;
    }
    uint64_t here = [file loadedFrom:scan] - scan;
    if (here < n && here < 4096) {
        [file want:scan];
        return NO;
    }
    n = MIN(n, here);
    const uint8_t *p = [file read:scan length:n].bytes;
    if (!p) return NO;
    size_t i = 0;
    BOOL some = NO;
    SOWMovieTrack *t = movie->tracks[0];
    while (i + 10 <= n) {
        int rate, channels, samples, head, l = frame(p + i, kind, &rate, &channels, &samples, &head);
        if (!l || rate != t->scale) {
            i++;
            continue;
        }
        if (i + l > n) break;
        [self add:(SOWSample){scan + i + head, l - head, samples, t->next, 0, YES} to:t];
        t->next += samples;
        i += l;
        some = YES;
    }
    if (i + 10 > n && !some) i = MAX(n - 9, 1);
    scan += i;
    if (!some && scan + n >= file->size) whole = YES;
    return i > 0 && !whole;
}

- (NSData *)read:(uint64_t)at length:(size_t)n {
    return stream ? [stream read:at length:n] : [file read:at length:n];
}

- (void)more:(double)until {
    if (state != 1 || stream) return;
    for (int i = 0; i < 64 && !whole; i++) {
        double have = INFINITY;
        for (SOWMovieTrack *t in movie->tracks)
            have = MIN(have, t->count ? (double)(t->samples[t->count - 1].decode - t->start) / t->scale : -1);
        if (have > until || !(kind == MP4 ? [self step] : [self stepSound])) return;
    }
}

// For sound without an index: start reading again near a time, judging by the usual number of bytes per second.
- (void)jump:(double)to {
    if (stream) {
        [stream jump:to];
        return;
    }
    // A film in fragments: read on from the part with that time, unless we are about there
    if (kind == MP4 && marks) {
        double end = INFINITY, from = 0;
        for (SOWMovieTrack *t in movie->tracks) {
            if (t->count) {
                end = MIN(end, (double)(t->samples[t->count - 1].decode - t->start) / t->scale);
                from = MAX(from, (double)(t->samples[0].decode - t->start) / t->scale);
            }
        }
        if (to >= from - 0.2 && to < end + 5) return;
        int i = 0;
        while (i + 1 < marks && points[i + 1].time <= to)
            i++;
        for (SOWMovieTrack *t in movie->tracks) {
            t->count = 0;
            t->next = (int64_t)(points[i].time * t->scale) + t->start;
        }
        scan = points[i].at;
        whole = NO;
        return;
    }
    if (kind != MP3 && kind != ADTS) return;
    SOWMovieTrack *t = movie->tracks[0];
    double from = t->count ? (double)t->samples[0].decode / t->scale : 0, end = (double)t->next / t->scale;
    if (to >= from - 0.05 && to < end + 5) return;
    t->count = 0;
    scan = to < 0.1 ? soundFrom : MIN(file->size, soundFrom + (uint64_t)(to * rateOfBytes));
    t->next = to < 0.1 ? 0 : (int64_t)(to * t->scale);
    whole = NO;
}

- (void)probe {
    if (state) return;
    if (file->failure) {
        [self settle:2 error:file->failure];
        return;
    }
    if (stream) {
        if (stream->why) {
            [self refuse:stream->why];
        } else if (stream->ready) {
            movie = [stream->movie retain];
            [self settle:1 error:nil];
        }
        return;
    }
    if (!kind) {
        size_t n = MIN(8192, file->size - scan);
        if (scan >= file->size) {
            [self refuse:@"it is empty"];
            return;
        }
        if (![file has:scan length:n]) {
            [file want:scan];
            return;
        }
        NSData *d = [file read:scan length:n];
        const uint8_t *p = d.bytes;
        if (n < 12) {
            [self refuse:@"it is too short"];
            return;
        }
        if (!memcmp(p, "#EXTM3U", 7) || !memcmp(p, "\xef\xbb\xbf#EXTM3U", 10)) {
            if (file->size > 32 << 20 ? file->size != UINT64_MAX : ![file has:0 length:file->size]) {
                if (file->size != UINT64_MAX && file->size > 32 << 20)
                    [self refuse:@"its playlist is too long"];
                else
                    [file want:0];
                return;
            }
            kind = HLS;
            stream = [[SOWStream alloc] initWithFile:file text:[file read:0 length:file->size]];
            [self probe];
            return;
        }
        if (!memcmp(p, "ID3", 3)) {
            scan += 10 + ((p[6] & 127) << 21 | (p[7] & 127) << 14 | (p[8] & 127) << 7 | (p[9] & 127));
            [self probe];
            return;
        }
        uint32_t type = big(p + 4);
        int rate, channels, samples, head, l = 0;
        size_t i = 0;
        if (type == 'ftyp' || type == 'moov' || type == 'mdat' || type == 'free' || type == 'skip' || type == 'wide' ||
            type == 'styp') {
            kind = MP4;
        } else if (!memcmp(p, "RIFF", 4) && !memcmp(p + 8, "WAVE", 4)) {
            [self wave:p length:n];
            return;
        } else {
            for (; i + 10 < n; i++) {
                for (int k = MP3; k <= ADTS; k++) {
                    // Two in a row are no accident
                    if (!(l = frame(p + i, k, &rate, &channels, &samples, &head)) ||
                        (i + l + 10 < n && !frame(p + i + l, k, &rate, &channels, &samples, &head)))
                        continue;
                    frame(p + i, k, &rate, &channels, &samples, &head);
                    kind = k;
                    soundFrom = scan = scan + i;
                    AudioStreamBasicDescription a = {
                        rate, k == MP3 ? kAudioFormatMPEGLayer3 : kAudioFormatMPEG4AAC, 0, 0, samples, 0, channels};
                    NSData *cookie = nil;
                    double length = 0;
                    if (k == ADTS) {
                        uint8_t c[2] = {2 << 3 | (p[i + 2] >> 2 & 15) >> 1, (p[i + 2] >> 2 & 1) << 7 | channels << 3};
                        cookie = [NSData dataWithBytes:c length:2];
                        size_t at = i, m = 0;
                        int x;
                        while (at + 10 < n && (x = frame(p + at, k, &rate, &channels, &samples, &head))) {
                            at += x;
                            m++;
                        }
                        length = (double)(file->size - scan) / ((at - i) / MAX(m, 1)) * 1024 / rate;
                    } else {
                        int side = (p[i + 1] >> 3 & 3) == 3 ? channels == 1 ? 17 : 32 : channels == 1 ? 9 : 17;
                        const uint8_t *x = p + i + 4 + side;
                        length = (double)(file->size - scan) / l * samples / rate;
                        if (x + 12 < p + n && (!memcmp(x, "Xing", 4) || !memcmp(x, "Info", 4)) && x[7] & 1) {
                            length = (double)big(x + 8) * samples / rate;
                            scan += l;
                        }
                    } // a first frame that only counts the others
                    rateOfBytes = length > 0 ? (file->size - scan) / length : 16000;
                    [self onlySound:a cookie:cookie length:length];
                    [self settle:1 error:nil];
                    return;
                }
            }
        }
        if (!kind) {
            [self refuse:@"its kind is not known"];
            return;
        }
    }
    while (!state && !movie && [self step])
        ;
    if (movie && !state && !measured && movie->fragmented && isinf(movie->length)) {
        if (![self measure]) return;
        measured = YES;
    }
    if (movie)
        [self settle:1 error:nil];
    else if (!state && whole)
        [self refuse:@"it has no index"];
}

- (void)wave:(const uint8_t *)p length:(size_t)n {
    AudioStreamBasicDescription a = {0};
    size_t i = 12;
    while (i + 8 <= n) {
        uint64_t l = little(p + i + 4);
        if (!memcmp(p + i, "fmt ", 4) && l >= 16 && i + 24 <= n) {
            const uint8_t *f = p + i + 8;
            int format = f[0] | f[1] << 8;
            if (format == 0xfffe && l >= 26 && i + 34 <= n) format = f[24] | f[25] << 8;
            a.mSampleRate = little(f + 4);
            a.mChannelsPerFrame = f[2] | f[3] << 8;
            a.mBitsPerChannel = f[14] | f[15] << 8;
            a.mFormatID = kAudioFormatLinearPCM;
            a.mFramesPerPacket = 1;
            a.mBytesPerFrame = a.mBytesPerPacket = f[12] | f[13] << 8;
            a.mFormatFlags = kAudioFormatFlagIsPacked | (format == 3             ? kAudioFormatFlagIsFloat
                                                         : a.mBitsPerChannel > 8 ? kAudioFormatFlagIsSignedInteger
                                                                                 : 0);
            if ((format != 1 && format != 3) || a.mBytesPerFrame != a.mChannelsPerFrame * a.mBitsPerChannel / 8)
                a.mSampleRate = 0;
        } else if (!memcmp(p + i, "data", 4)) {
            if (!a.mSampleRate || !a.mBytesPerFrame || a.mSampleRate > 400000) break;
            uint64_t from = scan + i + 8, bytes = MIN(l, file->size - from);
            if (!l || l == UINT32_MAX) bytes = file->size - from;
            uint64_t frames = bytes / a.mBytesPerFrame;
            kind = WAV;
            whole = YES;
            SOWMovieTrack *t = [self onlySound:a cookie:nil length:frames / a.mSampleRate];
            for (uint64_t at = 0; at < frames; at += 2048) {
                uint32_t c = (uint32_t)MIN(2048, frames - at);
                [self add:(SOWSample){from + at * a.mBytesPerFrame, c * a.mBytesPerFrame, c, (int64_t)at, 0, YES} to:t];
            }
            [self settle:1 error:nil];
            return;
        }
        i += 8 + l + (l & 1);
    }
    [self refuse:@"this kind of WAV is not known"];
}

ALSO(@"AVURLAsset");
MISSING("asset");

@end

#pragma mark Taking their places

static BOOL canPlay(id me, SEL s, NSString *t) { return SOWCanPlay(t, NO); }

static BOOL canPlayWith(id me, SEL s, NSString *t, id o) { return SOWCanPlay(t, NO); }

static NSArray *types(id me, SEL s) {
    return @[
        @"video/mp4", @"audio/mp4", @"video/x-m4v", @"audio/x-m4a", @"video/quicktime", @"audio/mpeg", @"audio/mp3",
        @"audio/x-mp3", @"audio/x-mpeg", @"audio/wav", @"audio/x-wav", @"audio/wave", @"audio/vnd.wave", @"audio/aac",
        @"audio/aacp", @"application/vnd.apple.mpegurl", @"application/x-mpegurl", @"audio/mpegurl", @"audio/x-mpegurl"
    ];
}

__attribute__((constructor)) static void start(void) {
    NSDictionary *each = @{
        @"AVURLAsset" : [SOWAsset class],
        @"AVPlayerItem" : [SOWItem class],
        @"AVPlayer" : [SOWPlayer class],
        @"AVPlayerLayer" : [SOWPlayerLayer class],
        @"AVPlayerItemVideoOutput" : [SOWVideoOutput class]
    };
    for (NSString *n in each) {
        Class c = NSClassFromString(n), ours = each[n];
        if (!c) continue;
        IMP make = imp_implementationWithBlock(^id(Class me) { return [ours alloc]; });
        class_replaceMethod(object_getClass(c), @selector(alloc), make, "@@:");
        class_replaceMethod(object_getClass(c), @selector(allocWithZone:), make, "@@:^v");
    }
    Class a = object_getClass(NSClassFromString(@"AVURLAsset"));
    class_replaceMethod(a, sel_getUid("audiovisualMIMETypes"), (IMP)types, "@@:");
    class_replaceMethod(a, sel_getUid("isPlayableExtendedMIMEType:"), (IMP)canPlay, "c@:@");
    class_replaceMethod(a, sel_getUid("isPlayableExtendedMIMEType:options:"), (IMP)canPlayWith, "c@:@@");
}
