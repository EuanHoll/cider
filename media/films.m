// <video src> and <audio src>: AVURLAsset, AVPlayerItem, AVPlayer and AVPlayerLayer for films and sounds on the web. Darling's own player opens
// local files only. This one reads MP4, MP3, AAC and WAV itself (mp4.m) and streams (hls.m), loads through WebKit's session (file.m) and shows and plays with the
// renderers and the clock that MediaSource uses too (renderers.m).
#import "hls.h"
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>

#define MISSING(what) \
    - (NSMethodSignature *)methodSignatureForSelector:(SEL)s { NSMethodSignature *m = [super methodSignatureForSelector:s]; if (!m) { LOG(what ": %s is missing", sel_getName(s)); m = [NSMethodSignature signatureWithObjCTypes:"@@:@@@@"]; } return m; } \
    - (void)forwardInvocation:(NSInvocation *)i { id none = nil; [i setReturnValue:&none]; }
#define ALSO(name) - (BOOL)isKindOfClass:(Class)c { return [super isKindOfClass:c] || [NSStringFromClass(c) isEqual:name]; }  // WebKit checks what it casts
static void onMain(void (^b)(void)) { if (pthread_main_np()) b(); else dispatch_async(dispatch_get_main_queue(), b); }
static uint32_t big(const uint8_t *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }
static uint32_t little(const uint8_t *p) { return (uint32_t)p[3] << 24 | p[2] << 16 | p[1] << 8 | p[0]; }

#pragma mark Asset

@interface SOWResourceLoader : NSObject { @public SOWFile *file; } @end
@implementation SOWResourceLoader
- (void)dealloc { [file release]; [super dealloc]; }
- (void)setDelegate:(id)d queue:(dispatch_queue_t)q {}
- (void)setURLSession:(id)s { [file->session autorelease]; file->session = [s retain]; }
- (id)URLSession { return file->session; }
- (id)URLSessionDataDelegate { return file; }
- (NSOperationQueue *)URLSessionDataDelegateQueue { static NSOperationQueue *q; static dispatch_once_t o; dispatch_once(&o, ^{ q = [NSOperationQueue new]; q.maxConcurrentOperationCount = 1; }); return q; }
MISSING("resource loader")
@end

enum { UNKNOWN, MP4, MP3, ADTS, WAV, HLS };
@interface SOWAsset : NSObject { @public SOWFile *file; SOWResourceLoader *loader; SOWMovie *movie; SOWStream *stream; int kind; uint64_t scan, soundFrom; int state; NSError *error; NSMutableArray *waiting; SOWPending *due; size_t room; double rateOfBytes; BOOL whole, measured; void (^first)(void); struct point { double time; uint64_t at; } *points; int marks; } @end  // scan: how far the file was read for samples; whole: no more will come
@implementation SOWAsset
- (id)initWithURL:(NSURL *)u options:(NSDictionary *)o { if ((self = [super init])) { file = [[SOWFile alloc] initWithURL:u]; loader = [SOWResourceLoader new]; loader->file = [file retain]; waiting = [NSMutableArray new]; } return self; }
- (void)dealloc { SOWFile *f = file; SOWStream *s = stream; dispatch_async(f->work, ^{ [f close]; [s release]; [f release]; }); [loader release]; [movie release]; [error release]; [waiting release]; [first release]; free(due); free(points); [super dealloc]; }
- (id)resourceLoader { return loader; }
- (NSURL *)URL { return file->url; }
- (NSURL *)resolvedURL { return file->final ?: file->url; }
- (NSArray *)tracks { return state == 1 ? movie->tracks : @[]; }
- (NSArray *)tracksWithMediaType:(NSString *)t { NSMutableArray *a = [NSMutableArray array]; for (SOWMovieTrack *x in self.tracks) if ([[x mediaType] isEqual:t]) [a addObject:x]; return a; }
- (NSArray *)tracksWithMediaCharacteristic:(NSString *)c { NSMutableArray *a = [NSMutableArray array]; for (SOWMovieTrack *x in self.tracks) if ([x hasMediaCharacteristic:c]) [a addObject:x]; return a; }
- (CMTime)duration { return movie && !(stream && stream->live) ? [(AVAsset *)movie duration] : kCMTimeIndefinite; }
- (CGSize)naturalSize { for (SOWMovieTrack *t in self.tracks) if (t->video) return t->size; return CGSizeZero; }
- (CGAffineTransform)preferredTransform { return CGAffineTransformIdentity; }
- (float)preferredVolume { return 1; } - (float)preferredRate { return 1; }
- (BOOL)isPlayable { return state == 1; } - (BOOL)hasProtectedContent { return NO; } - (BOOL)providesPreciseDurationAndTiming { return NO; }
- (NSArray *)variants { return @[]; } - (NSArray *)availableChapterLocales { return @[]; } - (NSArray *)commonMetadata { return @[]; } - (NSArray *)metadata { return @[]; } - (NSArray *)availableMetadataFormats { return @[]; }
- (NSArray *)availableMediaCharacteristicsWithMediaSelectionOptions { return @[]; } - (id)mediaSelectionGroupForMediaCharacteristic:(NSString *)c { return nil; } - (NSArray *)chapterMetadataGroupsWithTitleLocale:(id)l containingItemsWithCommonKeys:(id)k { return @[]; }
- (id)valueForKey:(NSString *)k { return [k isEqual:@"playable"] ? @(self.isPlayable) : [super valueForKey:k]; }
- (long)statusOfValueForKey:(NSString *)k error:(NSError **)e { if (e) *e = state == 2 ? error : nil; return state == 1 ? AVKeyValueStatusLoaded : state == 2 ? AVKeyValueStatusFailed : waiting.count ? AVKeyValueStatusLoading : AVKeyValueStatusUnknown; }
- (void)loadValuesAsynchronouslyForKeys:(NSArray *)k completionHandler:(void (^)(void))done {
    done = [[done copy] autorelease]; [self retain]; dispatch_async(file->work, ^{ @autoreleasepool {
        if (done) { if (state) dispatch_async(dispatch_get_global_queue(0, 0), done); else [waiting addObject:done]; }
        if (!state && !file->news) { __block SOWAsset *me = self; file->news = [^{ [me probe]; } copy]; [self probe]; } [self release];
    } });
}
- (void)cancelLoading { [self retain]; dispatch_async(file->work, ^{ if (!state) { [file close]; [self settle:3 error:nil]; } [self release]; }); }
- (void)settle:(int)s error:(NSError *)e {
    if (state) return; error = [e retain]; state = s; LOG("film: %s, %lu tracks, %g s", s == 1 ? "ready" : "failed", movie ? (unsigned long)movie->tracks.count : 0, movie ? movie->length : 0); [file->news release]; file->news = nil;
    if (first) { first(); [first release]; first = nil; }  // our item, so that its size and tracks are out before WebKit hears of the film
    for (void (^b)(void) in waiting) dispatch_async(dispatch_get_global_queue(0, 0), b); [waiting removeAllObjects];
}
- (void)refuse:(NSString *)why { LOG("film: %s", why.UTF8String); [self settle:2 error:[NSError errorWithDomain:AVFoundationErrorDomain code:-11828 userInfo:@{ NSLocalizedDescriptionKey: why }]]; }

// Steps over one box. YES if that worked, NO if its bytes are still to come or it is the last.
- (BOOL)step {
    if (scan >= file->size) { whole = YES; return NO; } if (scan + 8 > file->size) { whole = YES; return NO; } size_t n = MIN(16, file->size - scan); const uint8_t *p = [file read:scan length:n].bytes; if (!p) { [file want:scan]; return NO; }
    uint64_t size = big(p); uint32_t type = big(p + 4); size_t head = 8; if (size == 1 && n == 16) size = (uint64_t)big(p + 8) << 32 | big(p + 12), head = 16; else if (!size) size = file->size - scan; if (size < head || size > file->size - scan) { size = file->size - scan; if (type == 'moov' || type == 'moof') { whole = YES; return NO; } }
    if (type == 'moov' && !movie) {
        if (size > 256 << 20) { [self refuse:@"its index is too big"]; return NO; } NSData *d = [file read:scan length:size]; if (!d) { [file want:scan]; return NO; } const uint8_t *b = d.bytes;
        SOWMovie *m = SOWReadMovie((SOWBox){ b + head, b + size }); if (!m || m->protected) { [self refuse:m ? @"it is protected" : @"nothing in it can be played"]; return NO; } movie = [m retain]; if (!m->fragmented) whole = YES;
    } else if (type == 'moof' && movie) {
        if (size > 64 << 20) { whole = YES; return NO; } NSData *d = [file read:scan length:size]; if (!d) { [file want:scan]; return NO; } const uint8_t *b = d.bytes; size_t c = SOWReadFragment(movie, (SOWBox){ b + head, b + size }, scan, &due, &room);
        for (size_t i = 0; i < c; i++) [self add:due[i].s to:due[i].t];
    }
    scan += size; return YES;
}
- (void)add:(SOWSample)s to:(SOWMovieTrack *)t { if (!(t->count & (t->count - 1))) { SOWSample *more = realloc(t->samples, MAX(t->count * 2, 1) * sizeof s); if (!more) return; t->samples = more; } t->samples[t->count++] = s; }

// How long a film in fragments is, if its header doesn't say, and where its parts are: from 'sidx' at the start or 'mfra' at the end. YES when done.
- (void)mark:(double)time at:(uint64_t)at { if (!(marks & (marks - 1))) { struct point *more = realloc(points, MAX(marks * 2, 1) * sizeof *points); if (!more) return; points = more; } points[marks++] = (struct point){ time, at }; }
- (NSData *)box:(uint64_t)at kind:(uint32_t)kind_ wait:(BOOL *)wait {  // the contents
    if (at + 8 > file->size) return nil; NSData *d = [file read:at length:8]; if (!d) { [file want:at]; *wait = YES; return nil; } uint32_t n = big(d.bytes), t = big((uint8_t *)d.bytes + 4); if (t != kind_ || n < 8 || n > 16 << 20 || n > file->size - at) return nil;
    d = [file read:at + 8 length:n - 8]; if (!d) [file want:at], *wait = YES; return d;
}
- (BOOL)measure {
    if (file->plain || file->size == UINT64_MAX || file->size < 64) return YES; BOOL wait = NO; NSData *d = [self box:scan kind:'sidx' wait:&wait]; if (wait) return NO;
    if (d) {
        SOWBox b = { d.bytes, (uint8_t *)d.bytes + d.length }; int v = (int)(take(&b, 4) >> 24); skip(&b, 4); double scale = take(&b, 4), at = take(&b, v ? 8 : 4) / MAX(scale, 1); uint64_t place = scan + 8 + d.length + take(&b, v ? 8 : 4); int n = (int)take(&b, 4) & 0xffff; if (!scale) return YES;
        while (n-- && left(&b) >= 12) { [self mark:at at:place]; place += take(&b, 4) & 0x7fffffff; at += take(&b, 4) / scale; skip(&b, 4); } if (marks) movie->length = at; return YES;
    }
    d = [file read:file->size - 16 length:16]; if (!d) { [file want:file->size - 16]; return NO; } const uint8_t *p = d.bytes; uint32_t n = big(p + 12); if (big(p + 4) != 'mfro' || n < 24 || n > file->size) return YES;
    d = [self box:file->size - n kind:'mfra' wait:&wait]; if (wait) return NO; if (!d) return YES; SOWBox all = { d.bytes, (uint8_t *)d.bytes + d.length }, b; uint32_t type; uint64_t last = 0; marks = 0;
    while (SOWNextBox(&all, &b, &type)) {
        if (type != 'tfra') continue; int v = (int)(take(&b, 4) >> 24); uint32_t number = (uint32_t)take(&b, 4), l = (uint32_t)take(&b, 4), c = (uint32_t)take(&b, 4), rest = (l >> 4 & 3) + (l >> 2 & 3) + (l & 3) + 3; SOWMovieTrack *t = nil; for (SOWMovieTrack *x in movie->tracks) if (x->number == number) t = x;
        BOOL use = t && !marks; while (c-- && left(&b) >= (v ? 16 : 8)) { uint64_t time = take(&b, v ? 8 : 4), at = take(&b, v ? 8 : 4); skip(&b, rest); if (use) [self mark:((double)time - t->start) / t->scale at:at]; last = MAX(last, at); }
    }
    d = [self box:last kind:'moof' wait:&wait]; if (wait) { marks = 0; return NO; } if (!d) return YES; int64_t next[2] = { 0 }; int i = 0; for (SOWMovieTrack *t in movie->tracks) if (i < 2) next[i++] = t->next;
    size_t c = SOWReadFragment(movie, (SOWBox){ d.bytes, (uint8_t *)d.bytes + d.length }, last, &due, &room); double end = 0; for (size_t k = 0; k < c; k++) end = MAX(end, (double)(due[k].s.decode + due[k].s.duration - due[k].t->start) / due[k].t->scale);
    i = 0; for (SOWMovieTrack *t in movie->tracks) if (i < 2) t->next = next[i++]; if (end > 0) movie->length = end; return YES;
}

// MP3 and AAC are one frame after the other, each with its length; there is no index.
static int frame(const uint8_t *p, int kind, int *rate, int *channels, int *samples, int *head) {
    if (p[0] != 0xff || (p[1] & 0xe0) != 0xe0) return 0;
    if (kind == ADTS) { static const int r[16] = { 96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350 }; if ((p[1] & 0xf6) != 0xf0) return 0; *rate = r[p[2] >> 2 & 15]; *channels = (p[2] & 1) << 2 | p[3] >> 6; *samples = 1024; *head = p[1] & 1 ? 7 : 9; int n = (p[3] & 3) << 11 | p[4] << 3 | p[5] >> 5; return *rate && n > *head ? n : 0; }
    static const short kbits[2][16] = { { 0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320 }, { 0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160 } }; static const int rates[3] = { 44100, 48000, 32000 };
    int v = p[1] >> 3 & 3, layer = p[1] >> 1 & 3, b = p[2] >> 4, r = p[2] >> 2 & 3; if (v == 1 || layer != 1 || !b || b == 15 || r == 3) return 0; BOOL low = v != 3;
    *rate = rates[r] >> (v == 3 ? 0 : v == 2 ? 1 : 2); *channels = p[3] >> 6 == 3 ? 1 : 2; *samples = low ? 576 : 1152; *head = 0; return *samples / 8 * kbits[low][b] * 1000 / *rate + (p[2] >> 1 & 1);
}
- (SOWMovieTrack *)onlySound:(AudioStreamBasicDescription)a cookie:(NSData *)c length:(double)l {
    SOWMovieTrack *t = [[SOWMovieTrack new] autorelease]; t->number = 1; t->scale = a.mSampleRate; t->turn = CGAffineTransformIdentity; t->length = l; CMAudioFormatDescriptionCreate(NULL, &a, 0, NULL, c.length, c.bytes, NULL, &t->format);
    movie = [SOWMovie new]; movie->tracks = [[NSMutableArray alloc] initWithObjects:t, nil]; movie->length = l; t->asset = movie; return t;
}
- (BOOL)stepSound {  // adds the frames in the next 64 KB
    size_t n = MIN(65536, file->size - scan); if (scan >= file->size || n < 10) { whole = YES; return NO; } uint64_t here = [file loadedFrom:scan] - scan; if (here < n && here < 4096) { [file want:scan]; return NO; } n = MIN(n, here); const uint8_t *p = [file read:scan length:n].bytes; if (!p) return NO;
    size_t i = 0; BOOL some = NO; SOWMovieTrack *t = movie->tracks[0];
    while (i + 10 <= n) { int rate, channels, samples, head, l = frame(p + i, kind, &rate, &channels, &samples, &head); if (!l || rate != t->scale) { i++; continue; } if (i + l > n) break; [self add:(SOWSample){ scan + i + head, l - head, samples, t->next, 0, YES } to:t]; t->next += samples; i += l; some = YES; }
    if (i + 10 > n && !some) i = MAX(n - 9, 1); scan += i; if (!some && scan + n >= file->size) whole = YES; return i > 0 && !whole;
}
- (NSData *)read:(uint64_t)at length:(size_t)n { return stream ? [stream read:at length:n] : [file read:at length:n]; }
- (void)more:(double)until { if (state != 1 || stream) return; for (int i = 0; i < 64 && !whole; i++) { double have = INFINITY; for (SOWMovieTrack *t in movie->tracks) have = MIN(have, t->count ? (double)(t->samples[t->count - 1].decode - t->start) / t->scale : -1); if (have > until || !(kind == MP4 ? [self step] : [self stepSound])) return; } }
// For sound without an index: start reading again near a time, judging by the usual number of bytes per second.
- (void)jump:(double)to {
    if (stream) { [stream jump:to]; return; }
    if (kind == MP4 && marks) {  // a film in fragments: read on from the part with that time, unless we are about there
        double end = INFINITY, from = 0; for (SOWMovieTrack *t in movie->tracks) if (t->count) end = MIN(end, (double)(t->samples[t->count - 1].decode - t->start) / t->scale), from = MAX(from, (double)(t->samples[0].decode - t->start) / t->scale); if (to >= from - 0.2 && to < end + 5) return;
        int i = 0; while (i + 1 < marks && points[i + 1].time <= to) i++; for (SOWMovieTrack *t in movie->tracks) t->count = 0, t->next = (int64_t)(points[i].time * t->scale) + t->start; scan = points[i].at; whole = NO; return;
    }
    if (kind != MP3 && kind != ADTS) return; SOWMovieTrack *t = movie->tracks[0]; double from = t->count ? (double)t->samples[0].decode / t->scale : 0, end = (double)t->next / t->scale; if (to >= from - 0.05 && to < end + 5) return;
    t->count = 0; scan = to < 0.1 ? soundFrom : MIN(file->size, soundFrom + (uint64_t)(to * rateOfBytes)); t->next = to < 0.1 ? 0 : (int64_t)(to * t->scale); whole = NO;
}

- (void)probe {
    if (state) return; if (file->failure) { [self settle:2 error:file->failure]; return; }
    if (stream) { if (stream->why) [self refuse:stream->why]; else if (stream->ready) { movie = [stream->movie retain]; [self settle:1 error:nil]; } return; }
    if (!kind) {
        size_t n = MIN(8192, file->size - scan); if (scan >= file->size) { [self refuse:@"it is empty"]; return; } if (![file has:scan length:n]) { [file want:scan]; return; } NSData *d = [file read:scan length:n]; const uint8_t *p = d.bytes;
        if (n < 12) { [self refuse:@"it is too short"]; return; }
        if (!memcmp(p, "#EXTM3U", 7) || !memcmp(p, "\xef\xbb\xbf#EXTM3U", 10)) { if (file->size > 32 << 20 ? file->size != UINT64_MAX : ![file has:0 length:file->size]) { if (file->size != UINT64_MAX && file->size > 32 << 20) [self refuse:@"its playlist is too long"]; else [file want:0]; return; } kind = HLS; stream = [[SOWStream alloc] initWithFile:file text:[file read:0 length:file->size]]; [self probe]; return; }
        if (!memcmp(p, "ID3", 3)) { scan += 10 + ((p[6] & 127) << 21 | (p[7] & 127) << 14 | (p[8] & 127) << 7 | (p[9] & 127)); [self probe]; return; }
        uint32_t type = big(p + 4); int rate, channels, samples, head, l = 0; size_t i = 0;
        if (type == 'ftyp' || type == 'moov' || type == 'mdat' || type == 'free' || type == 'skip' || type == 'wide' || type == 'styp') kind = MP4;
        else if (!memcmp(p, "RIFF", 4) && !memcmp(p + 8, "WAVE", 4)) { [self wave:p length:n]; return; }
        else for (; i + 10 < n; i++) for (int k = MP3; k <= ADTS; k++) {
            if (!(l = frame(p + i, k, &rate, &channels, &samples, &head)) || (i + l + 10 < n && !frame(p + i + l, k, &rate, &channels, &samples, &head))) continue;  // two in a row are no accident
            frame(p + i, k, &rate, &channels, &samples, &head); kind = k; soundFrom = scan = scan + i; AudioStreamBasicDescription a = { rate, k == MP3 ? kAudioFormatMPEGLayer3 : kAudioFormatMPEG4AAC, 0, 0, samples, 0, channels }; NSData *cookie = nil; double length = 0;
            if (k == ADTS) { uint8_t c[2] = { 2 << 3 | (p[i + 2] >> 2 & 15) >> 1, (p[i + 2] >> 2 & 1) << 7 | channels << 3 }; cookie = [NSData dataWithBytes:c length:2]; size_t at = i, m = 0; int x; while (at + 10 < n && (x = frame(p + at, k, &rate, &channels, &samples, &head))) at += x, m++; length = (double)(file->size - scan) / ((at - i) / MAX(m, 1)) * 1024 / rate; }
            else { int side = (p[i + 1] >> 3 & 3) == 3 ? channels == 1 ? 17 : 32 : channels == 1 ? 9 : 17; const uint8_t *x = p + i + 4 + side; length = (double)(file->size - scan) / l * samples / rate; if (x + 12 < p + n && (!memcmp(x, "Xing", 4) || !memcmp(x, "Info", 4)) && x[7] & 1) length = (double)big(x + 8) * samples / rate, scan += l; }  // a first frame that only counts the others
            rateOfBytes = length > 0 ? (file->size - scan) / length : 16000; [self onlySound:a cookie:cookie length:length]; [self settle:1 error:nil]; return;
        }
        if (!kind) { [self refuse:@"its kind is not known"]; return; }
    }
    while (!state && !movie && [self step]); if (movie && !state && !measured && movie->fragmented && isinf(movie->length)) { if (![self measure]) return; measured = YES; } if (movie) [self settle:1 error:nil]; else if (!state && whole) [self refuse:@"it has no index"];
}
- (void)wave:(const uint8_t *)p length:(size_t)n {
    AudioStreamBasicDescription a = { 0 }; size_t i = 12;
    while (i + 8 <= n) {
        uint64_t l = little(p + i + 4); if (!memcmp(p + i, "fmt ", 4) && l >= 16 && i + 24 <= n) {
            const uint8_t *f = p + i + 8; int format = f[0] | f[1] << 8; if (format == 0xfffe && l >= 26 && i + 34 <= n) format = f[24] | f[25] << 8; a.mSampleRate = little(f + 4); a.mChannelsPerFrame = f[2] | f[3] << 8; a.mBitsPerChannel = f[14] | f[15] << 8; a.mFormatID = kAudioFormatLinearPCM; a.mFramesPerPacket = 1;
            a.mBytesPerFrame = a.mBytesPerPacket = f[12] | f[13] << 8; a.mFormatFlags = kAudioFormatFlagIsPacked | (format == 3 ? kAudioFormatFlagIsFloat : a.mBitsPerChannel > 8 ? kAudioFormatFlagIsSignedInteger : 0); if ((format != 1 && format != 3) || a.mBytesPerFrame != a.mChannelsPerFrame * a.mBitsPerChannel / 8) a.mSampleRate = 0;
        } else if (!memcmp(p + i, "data", 4)) {
            if (!a.mSampleRate || !a.mBytesPerFrame || a.mSampleRate > 400000) break; uint64_t from = scan + i + 8, bytes = MIN(l, file->size - from); if (!l || l == UINT32_MAX) bytes = file->size - from; uint64_t frames = bytes / a.mBytesPerFrame; kind = WAV; whole = YES;
            SOWMovieTrack *t = [self onlySound:a cookie:nil length:frames / a.mSampleRate]; for (uint64_t at = 0; at < frames; at += 2048) { uint32_t c = (uint32_t)MIN(2048, frames - at); [self add:(SOWSample){ from + at * a.mBytesPerFrame, c * a.mBytesPerFrame, c, (int64_t)at, 0, YES } to:t]; } [self settle:1 error:nil]; return;
        }
        i += 8 + l + (l & 1);
    }
    [self refuse:@"this kind of WAV is not known"];
}
ALSO(@"AVURLAsset") MISSING("asset")
@end

#pragma mark Player, item and layer

@class SOWPlayer, SOWItem;
@interface SOWPlayerLayer : CALayer { SOWPlayer *player; CALayer *picture; NSString *gravity; BOOL ready; CGAffineTransform turn; CGSize shape; } - (void)sowTake:(SOWItem *)i; @end
@interface SOWItemTrack : NSObject { @public SOWMovieTrack *track; SOWItem *item; BOOL enabled; } @end
struct feed { SOWMovieTrack *t; id renderer; size_t next; double fed; int format; };

@interface SOWItem : NSObject { @public
    SOWAsset *asset; SOWPlayer *player; struct feed feeds[2]; int count; dispatch_source_t timer; id clock; double wanted, target, hidden; BOOL running, seeking, ended; void (^sought)(BOOL); NSString *pitch; int beats; NSMutableArray *outputs; CALayer *surface; dispatch_queue_t work; CGSize shape; }
@property (nonatomic) long status; @property (nonatomic, retain) NSError *error; @property (nonatomic, retain) NSArray *tracks, *loadedTimeRanges, *seekableTimeRanges; @property (nonatomic) CGSize presentationSize; @property (nonatomic) CMTime duration;
@property (nonatomic, getter=isPlaybackLikelyToKeepUp) BOOL playbackLikelyToKeepUp; @property (nonatomic, getter=isPlaybackBufferFull) BOOL playbackBufferFull; @property (nonatomic, getter=isPlaybackBufferEmpty) BOOL playbackBufferEmpty; @property (nonatomic) BOOL hasEnabledAudio, hasEnabledVideo, canPlayFastForward, canPlayFastReverse;
@end
@interface SOWPlayer : NSObject { @public id clock; SOWItem *item; float loud; BOOL quiet; SOWPlayerLayer *layer; float asked; }  // layer: not kept
@property (nonatomic) long status, timeControlStatus; @property (nonatomic, retain) NSError *error; @property (nonatomic) BOOL allowsExternalPlayback, externalPlaybackActive, outputObscuredDueToInsufficientExternalProtection, automaticallyWaitsToMinimizeStalling, appliesMediaSelectionCriteriaAutomatically;
@property (nonatomic, copy) NSString *audioOutputDeviceUniqueID; @property (nonatomic) long actionAtItemEnd;
- (void)sowEnded; @end

@implementation SOWItemTrack
- (void)dealloc { [track release]; [super dealloc]; }
- (id)assetTrack { return track; }
- (BOOL)isEnabled { return enabled; }
- (void)setEnabled:(BOOL)e { enabled = e; if (item) for (int i = 0; i < item->count; i++) if (item->feeds[i].t == track && !track->video) [item->feeds[i].renderer setMuted:!e || (item->player && item->player->quiet)]; }
- (float)currentVideoFrameRate { return track->video ? [track nominalFrameRate] : 0; }
ALSO(@"AVPlayerItemTrack") MISSING("item track")
@end

@implementation SOWItem
@synthesize status, error, tracks, loadedTimeRanges, seekableTimeRanges, presentationSize, duration, playbackLikelyToKeepUp, playbackBufferFull, playbackBufferEmpty, hasEnabledAudio, hasEnabledVideo, canPlayFastForward, canPlayFastReverse;
+ (id)playerItemWithAsset:(id)a { return [[[self alloc] initWithAsset:a] autorelease]; }
- (id)initWithURL:(NSURL *)u { SOWAsset *a = [[[SOWAsset alloc] initWithURL:u options:nil] autorelease]; return [self initWithAsset:a]; }
- (id)initWithAsset:(id)a automaticallyLoadedAssetKeys:(id)k { return [self initWithAsset:a]; }
- (id)initWithAsset:(SOWAsset *)a { if ((self = [super init])) { asset = [a retain]; dispatch_retain(work = asset->file->work); duration = a->state == 1 ? [a duration] : kCMTimeIndefinite; playbackBufferEmpty = YES; tracks = [@[] retain]; loadedTimeRanges = [@[] retain]; seekableTimeRanges = [@[] retain]; outputs = [NSMutableArray new]; target = NAN; } return self; }
- (void)dealloc {
    if (timer) { dispatch_source_cancel(timer); dispatch_release(timer); } for (SOWItemTrack *t in tracks) t->item = nil; for (int i = 0; i < count; i++) [feeds[i].renderer stopRequestingMediaData], [feeds[i].renderer release];
    [clock release]; [asset release]; [error release]; [tracks release]; [loadedTimeRanges release]; [seekableTimeRanges release]; [sought release]; [pitch release]; [outputs release]; dispatch_release(work); [super dealloc];
}
// Darling's own setters for observed structs pass on garbage.
+ (BOOL)automaticallyNotifiesObserversForKey:(NSString *)k { return ![k isEqual:@"duration"] && ![k isEqual:@"presentationSize"] && [super automaticallyNotifiesObserversForKey:k]; }
- (void)setDuration:(CMTime)t { [self willChangeValueForKey:@"duration"]; duration = t; [self didChangeValueForKey:@"duration"]; }
- (void)setPresentationSize:(CGSize)s { [self willChangeValueForKey:@"presentationSize"]; presentationSize = s; [self didChangeValueForKey:@"presentationSize"]; }
- (id)asset { return asset; }
- (id)valueForKey:(NSString *)k { return [k isEqual:@"duration"] ? [NSValue valueWithCMTime:duration] : [k isEqual:@"presentationSize"] ? [NSValue valueWithSize:NSSizeFromCGSize(presentationSize)] : [super valueForKey:k]; }
- (double)now { double t = seconds([clock currentTime]); return isnan(t) ? 0 : t; }
- (CMTime)currentTime { double t = target, end = asset->movie ? asset->movie->length : 0; if (isnan(t)) t = self.now; return CMTimeMakeWithSeconds(MAX(0, isfinite(end) ? MIN(t, end) : t), 1000000); }
- (CMTimebaseRef)timebase { return [clock timebase]; }
- (void)setAudioTimePitchAlgorithm:(NSString *)a { [pitch autorelease]; pitch = [a copy]; for (int i = 0; i < count; i++) if (!feeds[i].t->video) [feeds[i].renderer setAudioTimePitchAlgorithm:a]; }
- (NSString *)audioTimePitchAlgorithm { return pitch; }
- (void)addOutput:(id)o { [outputs addObject:o]; if ([o respondsToSelector:@selector(sowSetItem:)]) [o performSelector:@selector(sowSetItem:) withObject:self]; }
- (void)removeOutput:(id)o { if ([o respondsToSelector:@selector(sowSetItem:)]) [o performSelector:@selector(sowSetItem:) withObject:nil]; [outputs removeObject:o]; }
- (NSArray *)outputs { return outputs; }
- (void)addMediaDataCollector:(id)c {} - (void)removeMediaDataCollector:(id)c {}
- (void)selectMediaOption:(id)o inMediaSelectionGroup:(id)g {} - (id)selectedMediaOptionInMediaSelectionGroup:(id)g { return nil; } - (id)currentDate { return nil; } - (id)accessLog { return nil; }
- (double)seekableTimeRangesLastModifiedTime { return 0; } - (double)liveUpdateInterval { return asset->stream && asset->stream->live ? asset->stream->target : 0; }
- (CVPixelBufferRef)sowShown { for (int i = 0; i < count; i++) if (feeds[i].t->video) return (CVPixelBufferRef)[(id)[feeds[i].renderer copyDisplayedPixelBuffer] autorelease]; return NULL; }

// The player has us now: read the film's description, then feed the renderers ten times a second and whenever something was loaded.
- (void)sowStart:(SOWPlayer *)p {
    player = p; clock = [p->clock retain]; if (asset->state == 1 && pthread_main_np()) { [self begin:NO]; return; } [self retain]; dispatch_async(work, ^{ @autoreleasepool {
        void (^go)(void) = ^{ if (clock) [self begin:YES]; [self release]; }; if (asset->state) go(); else { [asset->first release]; asset->first = [go copy]; [asset loadValuesAsynchronouslyForKeys:@[ @"tracks" ] completionHandler:nil]; }
    } });
}
- (void)begin:(BOOL)late {
    if (asset->state != 1) { NSError *e = asset->error; onMain(^{ self.error = e; self.status = 2; }); return; }
    NSMutableArray *all = [NSMutableArray array]; BOOL sound = NO, picture = NO; CGSize size = CGSizeZero;
    for (SOWMovieTrack *t in asset->movie->tracks) {
        BOOL *had = t->video ? &picture : &sound; SOWItemTrack *x = [[SOWItemTrack new] autorelease]; x->track = [t retain]; x->item = self; x->enabled = !*had; [all addObject:x]; if (*had || count == 2) continue; *had = YES;
        id r = t->video ? [NSClassFromString(@"AVSampleBufferVideoRenderer") new] : [AVSampleBufferAudioRenderer new]; feeds[count++] = (struct feed){ t, r, 0, NAN }; if (!t->video && pitch) [r setAudioTimePitchAlgorithm:pitch];
        if (t->video) { size = ((CGSize (*)(CMFormatDescriptionRef, Boolean, Boolean))SOWMediaSymbol("CMVideoFormatDescriptionGetPresentationDimensions"))(t->format, true, true); CGRect turned = CGRectApplyAffineTransform((CGRect){ CGPointZero, size }, t->turn); size = turned.size; }
    }
    double length = asset->movie->length; NSArray *seekable = [self seekable]; if (asset->stream && asset->stream->start > 0) [clock setRate:0 time:CMTimeMakeWithSeconds(asset->stream->start, 1000000)]; for (int i = 0; i < count; i++) [clock addRenderer:feeds[i].renderer];
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, work); __block SOWItem *me = self; dispatch_source_set_event_handler(timer, ^{ @autoreleasepool { [me feed]; } }); dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 10, NSEC_PER_MSEC * 5); 
    onMain(^{
        // WebKit passes a size on to the page only once it has taken in the film's description: in this very turn if it made us for a known film, or soon after.
        // First of all, since the page is told of the film at the same time.
        if (!late) self.presentationSize = size;
        for (SOWItemTrack *x in all) if (!x->track->video) [x setEnabled:x->enabled]; [player sowTuned]; self.tracks = all; self.hasEnabledAudio = sound; self.hasEnabledVideo = picture; self.duration = [asset duration]; self.seekableTimeRanges = seekable;
        self.canPlayFastForward = YES; self.status = 1; shape = size; [player->layer sowTake:self];
        if (late) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ self.presentationSize = size; }); dispatch_async(work, ^{ if (clock) { [asset->file->news release]; asset->file->news = [^{ [me feed]; } copy]; } dispatch_resume(timer); });
    });
}
- (void)sowStop {  // on the main thread
    id c = clock; clock = nil; player = nil; [self retain]; dispatch_async(work, ^{ @autoreleasepool {
        if (timer) dispatch_source_set_timer(timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0); [asset->file->news release]; asset->file->news = nil; for (int i = 0; i < count; i++) { [feeds[i].renderer flush]; [c removeRenderer:feeds[i].renderer atTime:kCMTimeZero completionHandler:nil]; }
        if (sought) { void (^s)(BOOL) = sought; sought = nil; onMain(^{ s(NO); [s release]; }); } [c release]; onMain(^{ [self release]; });
    } });
}
- (NSArray *)seekable {  // of a live stream what its list offers, but for the last parts, as others leave them out too
    double from = 0, to = asset->movie->length; if (asset->stream && asset->stream->live) from = asset->stream->from, to = MAX(from, asset->stream->edge - 3 * asset->stream->target);
    return isfinite(to) ? @[ [NSValue valueWithCMTimeRange:CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds(from, 90000), CMTimeMakeWithSeconds(to, 90000))] ] : @[];
}
static double shownAt(SOWMovieTrack *t, size_t i) { return (double)(t->samples[i].decode + t->samples[i].shift - t->start) / t->scale; }
- (void)feed {
    if (!clock || !count) return; double now = self.now, length = asset->movie->length, least = INFINITY; if (seeking) now = target; if (asset->file->failure) { NSError *e = asset->file->failure; onMain(^{ if (self.status != 2) { self.error = e; self.status = 2; } }); }
    [asset more:now + 8]; uint64_t from = UINT64_MAX; BOOL all = YES; SOWStream *stream = asset->stream;
    if (stream) { size_t gone[2]; [stream keep:now]; [stream cut:gone]; for (int i = 0; i < count; i++) feeds[i].next -= MIN(feeds[i].next, gone[i]); asset->whole = stream->whole; length = asset->movie->length; }
    for (int i = 0; i < count; i++) {
        struct feed *f = &feeds[i]; SOWMovieTrack *t = f->t; BOOL stuck = NO;
        while (f->next < t->count && [f->renderer isReadyForMoreMediaData]) {
            SOWSample *s = &t->samples[f->next]; NSData *d = [asset read:s->at length:s->size]; if (!d && stream) { f->next++; continue; } if (!d) { if (s->at + s->size > asset->file->size) { f->next = t->count; break; } [asset->file want:s->at]; stuck = YES; break; }
            CMSampleBufferRef b = SOWNewSample(t, s, d.bytes); double at = shownAt(t, f->next) + (double)s->duration / t->scale; if (b && t->video && at < hidden) { CFArrayRef a = CMSampleBufferGetSampleAttachmentsArray(b, true); if (a && CFArrayGetCount(a)) CFDictionarySetValue((void *)CFArrayGetValueAtIndex(a, 0), CFSTR("DoNotDisplay"), kCFBooleanTrue); }  // between the key frame and the place of a seek: decoded only
            if (b) { [f->renderer enqueueSampleBuffer:b]; CFRelease(b); } if (!(f->fed > at)) f->fed = at; f->next++; if (s->format != f->format) { f->format = s->format; if (t->video) [self grow:t to:s->format in:at - now]; }
        }
        BOOL done = asset->whole && f->next >= t->count; if (!done) { all = NO; least = MIN(least, isnan(f->fed) ? -1 : f->fed); } if (f->next < t->count) from = MIN(from, t->samples[f->next].at); (void)stuck;
    }
    if (asset->whole && isinf(length) && asset->movie->fragmented) {  // the end came in sight
        double end = 0; for (SOWMovieTrack *t in asset->movie->tracks) if (t->count) end = MAX(end, (double)(t->next - t->start) / t->scale); if (end > 0) { asset->movie->length = length = end; onMain(^{ self.duration = [asset duration]; self.seekableTimeRanges = @[ [NSValue valueWithCMTimeRange:CMTimeRangeMake(kCMTimeZero, duration)] ]; }); }
    }
    // Keep 8 MB ahead of what is needed next, and stop loading at 24 MB, so that a long film is not loaded whole.
    if (stream); else if (from != UINT64_MAX) { asset->file->limit = from + (24 << 20); if ([asset->file loadedFrom:from] < from + (8 << 20)) [asset->file want:from]; } else if (!asset->whole) asset->file->limit = UINT64_MAX;
    BOOL enough = all || least > now + (stream ? 1.5 : 0.4) || (least > now + 0.05 && (stream ? seconds(CMTimeRangeGetEnd([stream loaded])) > now + 2 : asset->file->size != UINT64_MAX) && [self full]), dry = !all && least < now + 0.03;
    if (seeking && (enough || least > now)) { seeking = NO; target = NAN; ended = NO; if (sought) { void (^s)(BOOL) = sought; sought = nil; onMain(^{ s(YES); [s release]; }); } }
    if (seeking && [self busy]) dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_MSEC), NSEC_PER_SEC / 10, NSEC_PER_MSEC);  // on the way there as fast as can be
    if (!seeking && wanted > 0 && !ended && !running && enough) { running = YES; [clock setRate:wanted]; [self tell:2]; }
    else if (running && dry) { running = NO; [clock setRate:0]; [self tell:1]; LOG("film: waits for data at %g", now); }
    if (running && isfinite(length) && now >= length - 0.002) { running = NO; ended = YES; wanted = 0; [clock setRate:0 time:CMTimeMakeWithSeconds(length, 1000000)]; onMain(^{ [player sowEnded]; [[NSNotificationCenter defaultCenter] postNotificationName:AVPlayerItemDidPlayToEndTimeNotification object:self]; }); }
    if (running && length - now < 0.15 * wanted) dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(length - now, 0.002) / wanted * 1e9)), NSEC_PER_SEC / 10, NSEC_PER_MSEC);
    if (playbackLikelyToKeepUp != enough || playbackBufferEmpty != dry) onMain(^{ if (playbackBufferEmpty != dry) self.playbackBufferEmpty = dry; if (playbackLikelyToKeepUp != enough) self.playbackLikelyToKeepUp = enough; });
    if (stream && stream->live && dry && now < stream->from - 1 && !seeking) { LOG("film: %g left the live window", now); [self seekToTime:CMTimeMakeWithSeconds(MAX(stream->from, stream->edge - 3 * stream->target), 90000)]; }  // after a long pause
    if (!(beats++ % 5)) { [self ranges]; if (stream) { NSArray *s = [self seekable]; CMTime d = [asset duration]; onMain(^{ if (![s isEqual:seekableTimeRanges]) self.seekableTimeRanges = s; if (CMTimeCompare(d, duration)) self.duration = d; }); } }
}
- (void)grow:(SOWMovieTrack *)t to:(int)format in:(double)wait {  // the quality changes with the next pictures
    if (format >= t->formats.count) return; CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions((CMFormatDescriptionRef)t->formats[format]); CGSize s = CGSizeMake(d.width, d.height); dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(wait, 0) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (clock && !CGSizeEqualToSize(presentationSize, s)) self.presentationSize = s; });
}
- (BOOL)busy { for (int i = 0; i < count; i++) if (feeds[i].t->video && feeds[i].next < feeds[i].t->count) return YES; return NO; }
- (BOOL)full { for (int i = 0; i < count; i++) if (feeds[i].next < feeds[i].t->count && [feeds[i].renderer isReadyForMoreMediaData]) return NO; return YES; }
- (void)tell:(long)s { onMain(^{ if (player && player.timeControlStatus != s && player->asked > 0) player.timeControlStatus = s; }); }
- (void)ranges {  // which times are loaded, by the picture, or the sound if there is none
    SOWMovieTrack *t = feeds[0].t; for (int i = 1; i < count; i++) if (feeds[i].t->video) t = feeds[i].t; NSMutableArray *a = [NSMutableArray array]; double from = NAN, to = 0, length = asset->movie->length; uint64_t a0 = 0, b0 = 0;
    if (asset->stream) { CMTimeRange r = [asset->stream loaded]; if (seconds(r.duration) > 0) [a addObject:[NSValue valueWithCMTimeRange:r]]; } else
    if (asset->kind == MP3 || asset->kind == ADTS) { for (int i = 0; i < asset->file->count; i++) { double x = MAX(0, ((double)asset->file->spans[i].from - asset->soundFrom) / asset->rateOfBytes), y = MIN(length, ((double)asset->file->spans[i].to - asset->soundFrom) / asset->rateOfBytes); if (y > x) [a addObject:[NSValue valueWithCMTimeRange:CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds(x, 90000), CMTimeMakeWithSeconds(y, 90000))]]; } }
    else for (size_t i = 0; i <= t->count; i++) {
        BOOL here = NO; if (i < t->count) { SOWSample *s = &t->samples[i]; if (s->at < a0 || s->at >= b0) { a0 = s->at; b0 = [asset->file loadedFrom:s->at]; } here = s->at + s->size <= b0; if (here) { double x = (double)(s->decode - t->start) / t->scale; if (isnan(from)) from = i ? x : 0; to = i + 1 == t->count && isfinite(length) && asset->whole ? length : x + (double)s->duration / t->scale; } }
        if (!here && !isnan(from)) { [a addObject:[NSValue valueWithCMTimeRange:CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds(MAX(from, 0), 90000), CMTimeMakeWithSeconds(to, 90000))]]; from = NAN; }
    }
    onMain(^{ if (![a isEqual:loadedTimeRanges]) self.loadedTimeRanges = a; });
}
- (void)sowRate:(double)r { dispatch_async(work, ^{ @autoreleasepool { wanted = r; if (r > 0) { if (ended && self.now < asset->movie->length - 0.01) ended = NO; if (running) [clock setRate:r]; else [self feed]; } else if (running) { running = NO; [clock setRate:0]; } } }); }
- (void)seekToTime:(CMTime)t { [self seekToTime:t toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:nil]; }
- (void)seekToTime:(CMTime)t completionHandler:(void (^)(BOOL))done { [self seekToTime:t toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:done]; }
- (void)seekToTime:(CMTime)t toleranceBefore:(CMTime)b toleranceAfter:(CMTime)a completionHandler:(void (^)(BOOL))done {
    double to = MAX(0, seconds(t)); if (isnan(to)) to = 0; done = [done copy]; target = to; dispatch_async(work, ^{ @autoreleasepool {
        if (sought) { void (^s)(BOOL) = sought; sought = nil; onMain(^{ s(NO); [s release]; }); } if (!clock || !count) { target = NAN; onMain(^{ if (done) done(NO), [done release]; }); return; }
        double length = asset->movie->length, x = isfinite(length) ? MIN(to, length) : to; sought = done; seeking = YES; ended = running = NO; target = x; hidden = isfinite(length) ? MIN(x, length - 0.5) : x; [clock setRate:0 time:CMTimeMakeWithSeconds(x, 1000000)]; [asset jump:x]; [asset more:x];
        double start = x; for (int k = 0; k < 2; k++) for (int i = 0; i < count; i++) {  // the picture first: it must begin at a key frame
            struct feed *f = &feeds[i]; SOWMovieTrack *m = f->t; if (m->video != !k) continue; [f->renderer flush]; f->fed = NAN; size_t lo = 0, hi = m->count; int64_t want = (int64_t)(start * m->scale) + m->start;
            while (lo < hi) { size_t mid = (lo + hi) / 2; if (m->samples[mid].decode <= want) lo = mid + 1; else hi = mid; } if (lo) lo--; while (lo && !m->samples[lo].key) lo--; f->next = lo;
        }
        [self feed];
    } });
}
- (void)cancelPendingSeeks { dispatch_async(work, ^{ if (sought) { void (^s)(BOOL) = sought; sought = nil; onMain(^{ s(NO); [s release]; }); } }); }
ALSO(@"AVPlayerItem") MISSING("item")
@end

@implementation SOWPlayer
@synthesize status, timeControlStatus, error, allowsExternalPlayback, externalPlaybackActive, outputObscuredDueToInsufficientExternalProtection, automaticallyWaitsToMinimizeStalling, appliesMediaSelectionCriteriaAutomatically, audioOutputDeviceUniqueID, actionAtItemEnd;
- (id)init { if ((self = [super init])) { clock = [AVSampleBufferRenderSynchronizer new]; loud = 1; status = 1; automaticallyWaitsToMinimizeStalling = YES; } return self; }
- (id)initWithPlayerItem:(id)i { if ((self = [self init])) [self replaceCurrentItemWithPlayerItem:i]; return self; }
- (id)initWithURL:(NSURL *)u { return [self initWithPlayerItem:[[[SOWItem alloc] initWithURL:u] autorelease]]; }
- (void)dealloc { [item sowStop]; [item release]; item = nil; [clock setRate:0]; [clock release]; clock = nil; [error release]; [audioOutputDeviceUniqueID release]; [super dealloc]; }
- (void)replaceCurrentItemWithPlayerItem:(SOWItem *)i { if (i == item) return; [self willChangeValueForKey:@"currentItem"]; [item sowStop]; [item autorelease]; item = [i retain]; [clock setRate:0 time:kCMTimeZero]; [i sowStart:self]; if (asked) [i sowRate:asked]; [self didChangeValueForKey:@"currentItem"]; }
- (id)currentItem { return item; }
- (CMTime)currentTime { return item ? [item currentTime] : kCMTimeZero; }
- (float)rate { return asked; }
- (void)setRate:(float)r { r = MAX(r, 0); BOOL new = r != asked; if (new) [self willChangeValueForKey:@"rate"]; asked = r; if (new) [self didChangeValueForKey:@"rate"]; long s = !r ? 0 : item && item->running ? 2 : 1; if (timeControlStatus != s) self.timeControlStatus = s; [item sowRate:r]; }
- (void)setRate:(float)r time:(CMTime)t atHostTime:(CMTime)h { [self setRate:r]; }
- (void)play { [self setRate:1]; } - (void)pause { [self setRate:0]; }
- (void)sowEnded { [self willChangeValueForKey:@"rate"]; asked = 0; [self didChangeValueForKey:@"rate"]; self.timeControlStatus = 0; }
- (void)sowTuned { for (int i = 0; item && i < item->count; i++) if (!item->feeds[i].t->video) { [item->feeds[i].renderer setVolume:loud]; BOOL on = YES; for (SOWItemTrack *t in item.tracks) if (t->track == item->feeds[i].t) on = t->enabled; [item->feeds[i].renderer setMuted:quiet || !on]; } }
- (float)volume { return loud; } - (void)setVolume:(float)v { loud = v; [self sowTuned]; } - (BOOL)isMuted { return quiet; } - (void)setMuted:(BOOL)m { quiet = m; [self sowTuned]; }
- (void)_setSuppressesAudioRendering:(BOOL)s {} - (void)setVideoRangeOverride:(id)o {}
- (void)setDisconnectedFromSystemAudio:(BOOL)d completionHandler:(void (^)(BOOL))done { if (done) { done = [[done copy] autorelease]; onMain(^{ done(YES); }); } }
- (void)seekToTime:(CMTime)t { [item seekToTime:t]; } - (void)seekToTime:(CMTime)t toleranceBefore:(CMTime)b toleranceAfter:(CMTime)a completionHandler:(void (^)(BOOL))d { [item seekToTime:t toleranceBefore:b toleranceAfter:a completionHandler:d]; }
- (void)setOutputContext:(id)c {} - (void)setClosedCaptionDisplayEnabled:(BOOL)e {} - (long)externalPlaybackType { return 0; } - (id)reasonForWaitingToPlay { return nil; } - (BOOL)preventsDisplaySleepDuringVideoPlayback { return NO; } - (void)setPreventsDisplaySleepDuringVideoPlayback:(BOOL)p {}
- (id)addPeriodicTimeObserverForInterval:(CMTime)i queue:(dispatch_queue_t)q usingBlock:(void (^)(CMTime))b { return [clock addPeriodicTimeObserverForInterval:i queue:q usingBlock:b]; }
- (id)addBoundaryTimeObserverForTimes:(NSArray *)t queue:(dispatch_queue_t)q usingBlock:(void (^)(void))b { return [clock addBoundaryTimeObserverForTimes:t queue:q usingBlock:b]; }
- (void)removeTimeObserver:(id)o { [clock removeTimeObserver:o]; }
ALSO(@"AVPlayer") MISSING("player")
@end

@implementation SOWPlayerLayer
+ (id)playerLayerWithPlayer:(id)p { SOWPlayerLayer *l = [[self new] autorelease]; [l setPlayer:p]; return l; }
- (id)init { if ((self = [super init])) { picture = [CALayer new]; picture.contentsGravity = kCAGravityResize; [self addSublayer:picture]; gravity = [AVLayerVideoGravityResizeAspect copy]; self.masksToBounds = YES; turn = CGAffineTransformIdentity; } return self; }
- (void)dealloc { if (player) [self setPlayer:nil]; [picture release]; [gravity release]; [super dealloc]; }
- (id)player { return player; }
- (void)setPlayer:(SOWPlayer *)p { if (p == player) return; if (player) { if (player->layer == self) player->layer = nil; if (player->item) [player->item sowSurface:nil owner:nil]; [player release]; } player = [p retain]; if (p) { p->layer = self; if (p->item) [self sowTake:p->item]; } }
- (void)sowTake:(SOWItem *)i { for (int k = 0; k < i->count; k++) if (i->feeds[k].t->video) { turn = i->feeds[k].t->turn; shape = i->shape; [self setNeedsLayout]; [self layoutIfNeeded]; [i sowSurface:picture owner:self]; } }
- (BOOL)isReadyForDisplay { return ready; }
- (void)sowDidShow { if (ready) return; [self willChangeValueForKey:@"readyForDisplay"]; ready = YES; [self didChangeValueForKey:@"readyForDisplay"]; }
- (NSString *)videoGravity { return gravity; }
- (void)setVideoGravity:(NSString *)g { [gravity autorelease]; gravity = [g copy]; [self setNeedsLayout]; }
- (void)setBounds:(CGRect)b { [super setBounds:b]; [self place]; }
- (void)setFrame:(CGRect)f { [super setFrame:f]; [self place]; }
- (void)layoutSublayers { [super layoutSublayers]; [self place]; }
- (void)place {  // the picture fills the layer or fits in it, turned as the film says (phones film sideways), whose y runs down while a layer's runs up
    CGSize b = self.bounds.size; double w = shape.width, h = shape.height; if (!w || !h || !b.width || !b.height) return; BOOL stretch = [gravity isEqual:AVLayerVideoGravityResize], fill = [gravity isEqual:AVLayerVideoGravityResizeAspectFill];
    double x = b.width / w, y = b.height / h, k = fill ? MAX(x, y) : MIN(x, y); if (!stretch) x = y = k; w *= x; h *= y; BOOL side = fabs(turn.b) > fabs(turn.a);
    [CATransaction begin]; [CATransaction setDisableActions:YES]; picture.bounds = side ? CGRectMake(0, 0, h, w) : CGRectMake(0, 0, w, h); picture.position = CGPointMake(b.width / 2, b.height / 2); picture.affineTransform = CGAffineTransformMake(turn.a, -turn.b, -turn.c, turn.d, 0, 0); [CATransaction commit];
}
- (CGRect)videoRect { return picture.frame; }
- (id)videoPerformanceMetrics { for (int i = 0; player && player->item && i < player->item->count; i++) if (player->item->feeds[i].t->video) return [player->item->feeds[i].renderer videoPerformanceMetrics]; return nil; }
ALSO(@"AVPlayerLayer")
@end

@implementation SOWItem (Surface)
- (void)sowSurface:(CALayer *)l owner:(SOWPlayerLayer *)o { for (int i = 0; i < count; i++) if (feeds[i].t->video) [feeds[i].renderer sowSetLayer:l owner:o]; }
@end

// drawImage(video), WebGL textures and films that no layer shows. WebKit collects the frames from here: while playing by the clock, else when told that there is one.
@interface SOWVideoOutput : NSObject { SOWItem *item; CVPixelBufferRef last; id delegate; dispatch_queue_t queue; BOOL waiting; } @end
@implementation SOWVideoOutput
- (id)initWithPixelBufferAttributes:(NSDictionary *)a { return [super init]; } - (id)initWithOutputSettings:(NSDictionary *)a { return [super init]; }
- (void)dealloc { CVPixelBufferRelease(last); if (queue) dispatch_release(queue); [super dealloc]; }
- (void)sowSetItem:(SOWItem *)i { @synchronized (self) { item = i; } }
- (void)setDelegate:(id)d queue:(dispatch_queue_t)q { @synchronized (self) { delegate = d; if (q) dispatch_retain(q); if (queue) dispatch_release(queue); queue = q; } } - (id)delegate { return delegate; } - (dispatch_queue_t)delegateQueue { return queue; }
- (CVPixelBufferRef)fresh { @synchronized (self) { CVPixelBufferRef p = [item sowShown]; return p != last ? p : NULL; } }
- (void)requestNotificationOfMediaDataChangeAsSoonAsPossible { @synchronized (self) { if (waiting) return; waiting = YES; } [self look]; }
- (void)look {  // for a new frame, until there is one
    @synchronized (self) { if (!queue || !delegate || !item) { waiting = NO; return; } dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC), queue, ^{ @autoreleasepool {
        if (!self.fresh) { [self look]; return; } id d; @synchronized (self) { waiting = NO; d = [[delegate retain] autorelease]; } if ([d respondsToSelector:@selector(outputMediaDataWillChange:)]) [d outputMediaDataWillChange:(id)self]; } }); }
}
- (void)requestNotificationOfMediaDataChangeWithAdvanceInterval:(double)i { [self requestNotificationOfMediaDataChangeAsSoonAsPossible]; }
- (CMTime)earliestAvailablePixelBufferItemTime { return self.fresh ? [item currentTime] : kCMTimeInvalid; }
- (BOOL)hasNewPixelBufferForItemTime:(CMTime)t { return self.fresh != NULL; }
- (CVPixelBufferRef)copyPixelBufferForItemTime:(CMTime)t itemTimeForDisplay:(CMTime *)d { if (d) *d = t; @synchronized (self) { CVPixelBufferRef p = self.fresh; if (!p) return NULL; CVPixelBufferRelease(last); last = CVPixelBufferRetain(p); return CVPixelBufferRetain(p); } }
- (CMTime)itemTimeForHostTime:(double)h { return [item currentTime]; } - (CMTime)itemTimeForMachAbsoluteTime:(int64_t)h { return [item currentTime]; } - (void)setSuppressesPlayerRendering:(BOOL)s {}
ALSO(@"AVPlayerItemVideoOutput") MISSING("video output")
@end

#pragma mark Taking their places

static BOOL canPlay(id me, SEL s, NSString *t) { return SOWCanPlay(t, NO); }
static BOOL canPlayWith(id me, SEL s, NSString *t, id o) { return SOWCanPlay(t, NO); }
static NSArray *types(id me, SEL s) { return @[ @"video/mp4", @"audio/mp4", @"video/x-m4v", @"audio/x-m4a", @"video/quicktime", @"audio/mpeg", @"audio/mp3", @"audio/x-mp3", @"audio/x-mpeg", @"audio/wav", @"audio/x-wav", @"audio/wave", @"audio/vnd.wave", @"audio/aac", @"audio/aacp", @"application/vnd.apple.mpegurl", @"application/x-mpegurl", @"audio/mpegurl", @"audio/x-mpegurl" ]; }
__attribute__((constructor)) static void start(void) {
    NSDictionary *each = @{ @"AVURLAsset": [SOWAsset class], @"AVPlayerItem": [SOWItem class], @"AVPlayer": [SOWPlayer class], @"AVPlayerLayer": [SOWPlayerLayer class], @"AVPlayerItemVideoOutput": [SOWVideoOutput class] };
    for (NSString *n in each) { Class c = NSClassFromString(n), ours = each[n]; if (!c) continue; IMP make = imp_implementationWithBlock(^id(Class me) { return [ours alloc]; }); class_replaceMethod(object_getClass(c), @selector(alloc), make, "@@:"); class_replaceMethod(object_getClass(c), @selector(allocWithZone:), make, "@@:^v"); }
    Class a = object_getClass(NSClassFromString(@"AVURLAsset")); class_replaceMethod(a, sel_getUid("audiovisualMIMETypes"), (IMP)types, "@@:"); class_replaceMethod(a, sel_getUid("isPlayableExtendedMIMEType:"), (IMP)canPlay, "c@:@"); class_replaceMethod(a, sel_getUid("isPlayableExtendedMIMEType:options:"), (IMP)canPlayWith, "c@:@@");
}
