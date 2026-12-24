// Shows video frames and plays sound at their times. WebKit hands over sample buffers, compressed or already decoded, ahead of time; a
// synchronizer owns the clock. Darling's classes show a frame as soon as it comes and take plain sound only, so WebKit gets these instead.
#import "protected.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>
#import <VideoToolbox/VideoToolbox.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>

@protocol SOWClocked - (void)sowSetTimebase:(CMTimebaseRef)b; - (void)sowSetFilm:(SOWFilm *)f; - (void)sowClockChanged; @end
#define NOTE(name) static NSString *const note_##name = @#name; TABLE(name, &note_##name)
NOTE(AVSampleBufferVideoRendererDidFailToDecodeNotification) NOTE(AVSampleBufferVideoRendererRequiresFlushToResumeDecodingDidChangeNotification) NOTE(AVSampleBufferVideoRendererDidFailToDecodeNotificationErrorKey)
NOTE(AVSampleBufferDisplayLayerReadyForDisplayDidChangeNotification) NOTE(AVSampleBufferAudioRendererWasFlushedAutomaticallyNotification)

#pragma mark Pixels

static CVPixelBufferRef newFrame(size_t w, size_t h) {
    CVPixelBufferRef b = NULL; CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_32BGRA, (CFDictionaryRef)@{ (id)kCVPixelBufferIOSurfacePropertiesKey: @{} }, &b); return b;
}
// One row of Y'CbCr with half-width color to BGRA, in 1/64 steps so that 16 bits are enough and the compiler can do many pixels at once.
static void row(const uint8_t *restrict y, const uint8_t *restrict cb, const uint8_t *restrict cr, int step, uint8_t *restrict out, size_t w, const short k[6]) {
    short u[16], v[16];
    for (size_t x = 0; x < w; x += 16) {
        size_t n = MIN(16, w - x); for (size_t i = 0; i < n; i++) { size_t c = (x + i) / 2 * step; u[i] = cb[c] - 128; v[i] = cr[c] - 128; }
        for (size_t i = 0; i < n; i++) {
            int l = (y[x + i] - k[0]) * k[1] + 32, b = (l + u[i] * k[2]) >> 6, g = (l - u[i] * k[3] - v[i] * k[4]) >> 6, r = (l + v[i] * k[5]) >> 6;
            uint8_t *o = out + (x + i) * 4; o[0] = b < 0 ? 0 : b > 255 ? 255 : b; o[1] = g < 0 ? 0 : g > 255 ? 255 : g; o[2] = r < 0 ? 0 : r > 255 ? 255 : r; o[3] = 255;
        }
    }
}
// Making shared memory for every picture costs more than filling it, so a film's pictures take turns in a few surfaces. One is free again
// when only this list holds it.
struct ring { CVPixelBufferRef b[16]; long held[16]; double since[16]; };
static double wall(void) { return CFAbsoluteTimeGetCurrent(); }
static void emptyRing(struct ring *r) { for (int i = 0; i < 16; i++) CVPixelBufferRelease(r->b[i]); memset(r, 0, sizeof *r); }
static CVPixelBufferRef ringFrame(struct ring *r, size_t w, size_t h) {
    if (r->b[0] && (CVPixelBufferGetWidth(r->b[0]) != w || CVPixelBufferGetHeight(r->b[0]) != h)) emptyRing(r); int i = 0;
    for (; i < 16 && r->b[i]; i++) {
        if (CFGetRetainCount(r->b[i]) > 1 || CFGetRetainCount(CVPixelBufferGetIOSurface(r->b[i])) > r->held[i]) { r->since[i] = 0; continue; }
        if (!r->since[i]) r->since[i] = wall(); if (wall() - r->since[i] > 0.04) { r->since[i] = 0; return CVPixelBufferRetain(r->b[i]); }        // a moment for a drawing that has begun
    }
    CVPixelBufferRef b = newFrame(w, h); if (b && i < 16 && CVPixelBufferGetIOSurface(b)) { r->held[i] = CFGetRetainCount(CVPixelBufferGetIOSurface(b)); r->b[i] = CVPixelBufferRetain(b); } return b;
}
static CVPixelBufferRef copyAsBGRA(CVPixelBufferRef in, struct ring *ring);
// The same frame as BGRA in an IOSurface, which a layer can show in another process.
CVPixelBufferRef SOWCopyAsBGRA(CVPixelBufferRef in) { return copyAsBGRA(in, NULL); }
static CVPixelBufferRef copyAsBGRA(CVPixelBufferRef in, struct ring *ring) {
    OSType f = CVPixelBufferGetPixelFormatType(in); if (f == kCVPixelFormatType_32BGRA && CVPixelBufferGetIOSurface(in)) return CVPixelBufferRetain(in);
    size_t w = CVPixelBufferGetWidth(in), h = CVPixelBufferGetHeight(in); CVPixelBufferRef out = ring ? ringFrame(ring, w, h) : newFrame(w, h); if (!out) return NULL;
    BOOL planar = f == 'y420' || f == 'f420', pair = f == '420v' || f == '420f', deep = f == 'x420' || f == 'xf20', full = f == 'f420' || f == '420f' || f == 'xf20', ok = YES;
    CFTypeRef matrix = CVBufferGetAttachment(in, kCVImageBufferYCbCrMatrixKey, NULL); BOOL hd = matrix ? !CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4) : h > 576;
    static const short tables[4][6] = { { 16, 75, 129, 25, 52, 102 }, { 0, 64, 113, 22, 46, 90 }, { 16, 75, 135, 14, 34, 115 }, { 0, 64, 119, 12, 30, 101 } }; const short *k = tables[hd * 2 + full];
    CVPixelBufferLockBaseAddress(in, kCVPixelBufferLock_ReadOnly); CVPixelBufferLockBaseAddress(out, 0);
    uint8_t *to = CVPixelBufferGetBaseAddress(out); size_t line = CVPixelBufferGetBytesPerRow(out);
    if (planar || pair || deep) {
        const uint8_t *p[3] = { 0 }; size_t s[3] = { 0 }; for (int i = 0; i < (planar ? 3 : 2); i++) p[i] = CVPixelBufferGetBaseAddressOfPlane(in, i), s[i] = CVPixelBufferGetBytesPerRowOfPlane(in, i);
        const uint8_t *p0 = p[0], *p1 = p[1], *p2 = p[2]; size_t s0 = s[0], s1 = s[1], s2 = s[2], strips = w * h > 500000 ? 4 : 1, part = (h + strips - 1) / strips;
        if (p0 && p1) dispatch_apply(strips, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^(size_t n) {
        uint8_t *narrow = deep ? malloc(w * 2 + 32) : NULL;
        for (size_t y = n * part; y < MIN(h, (n + 1) * part); y++) {
            const uint8_t *l = p0 + y * s0, *c = p1 + y / 2 * s1, *d = planar ? p2 + y / 2 * s2 : c + 1;
            if (deep) { for (size_t x = 0; x < w; x++) narrow[x] = l[x * 2 + 1]; for (size_t x = 0; x < (w + 1) / 2 * 2; x++) narrow[w + x] = c[x * 2 + 1]; l = narrow; c = narrow + w; d = c + 1; }  // the high byte of 10 bits
            row(l, c, d, planar ? 1 : 2, to + y * line, w, k);
        }
        free(narrow); });
    } else if (f == kCVPixelFormatType_32BGRA) for (size_t y = 0; y < h; y++) memcpy(to + y * line, (char *)CVPixelBufferGetBaseAddress(in) + y * CVPixelBufferGetBytesPerRow(in), w * 4);
    else { ok = NO; static OSType told; if (told != f) { told = f; LOG("frames of kind %c%c%c%c cannot be shown", f >> 24, f >> 16, f >> 8, f); } }
    CVPixelBufferUnlockBaseAddress(out, 0); CVPixelBufferUnlockBaseAddress(in, kCVPixelBufferLock_ReadOnly);
    if (!ok) { CVPixelBufferRelease(out); return NULL; } return out;
}

// WebKit decodes some kinds (AV1, VP9) in the page's process and copies every picture into a new frame here, for the renderer below. New shared
// memory for each cost more than the copying; nobody needs it shared, and its frames can take turns too.
#define KEPT 32
static struct { CVPixelBufferRef b[KEPT]; double used[KEPT]; BOOL sweeping; } plain; static pthread_mutex_t plainLock = PTHREAD_MUTEX_INITIALIZER;
static void sweep(void) {       // what nobody used for two seconds goes
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{
        int left = 0; pthread_mutex_lock(&plainLock);
        for (int i = 0; i < KEPT; i++) if (plain.b[i]) { if (CFGetRetainCount(plain.b[i]) == 1 && wall() - plain.used[i] > 2) { CVPixelBufferRelease(plain.b[i]); plain.b[i] = NULL; } else left++; }
        plain.sweeping = left > 0; pthread_mutex_unlock(&plainLock); if (left) sweep();
    });
}
GIVE(CVReturn, CVPixelBufferCreate, (CFAllocatorRef a, size_t w, size_t h, OSType f, CFDictionaryRef d, CVPixelBufferRef *out)) {
    BOOL ours = out && w * h > 50000 && (f == '420v' || f == '420f' || f == 'x420' || f == 'xf20') && getenv("SOW_SERVICE"); if (!ours) return CVPixelBufferCreate(a, w, h, f, d, out);
    int room = -1; *out = NULL; pthread_mutex_lock(&plainLock);
    for (int i = 0; i < KEPT && !*out; i++) {
        CVPixelBufferRef b = plain.b[i]; if (!b) { if (room < 0) room = i; continue; } if (CFGetRetainCount(b) > 1) { plain.used[i] = wall(); continue; }
        if (CVPixelBufferGetWidth(b) == w && CVPixelBufferGetHeight(b) == h && CVPixelBufferGetPixelFormatType(b) == f) { CVBufferRemoveAllAttachments(b); plain.used[i] = wall(); *out = CVPixelBufferRetain(b); }
    }
    CVReturn e = *out ? 0 : CVPixelBufferCreate(a, w, h, f, NULL, out);
    if (!e && room >= 0 && CFGetRetainCount(*out) == 1) { plain.b[room] = CVPixelBufferRetain(*out); plain.used[room] = wall(); if (!plain.sweeping) { plain.sweeping = YES; sweep(); } }
    pthread_mutex_unlock(&plainLock); return e;
}
// Darling's decoder makes new shared memory for each picture as well: a quarter of the processor time of a film with 60 a second. The pictures of the
// renderer below are never shown as they are, so theirs come from the same frames. The decoder calls CoreVideo itself, hence its pointer is replaced.
// A picture is made on the thread that asks for it; those WebKit asks for (it may send them to another process) stay as they were.
static __thread BOOL forUs; static CVReturn (*makeBuffer)(CFAllocatorRef, size_t, size_t, OSType, CFDictionaryRef, CVPixelBufferRef *);
static CVReturn decoderBuffer(CFAllocatorRef a, size_t w, size_t h, OSType f, CFDictionaryRef d, CVPixelBufferRef *out) { return forUs ? sow_CVPixelBufferCreate(a, w, h, f, d, out) : makeBuffer(a, w, h, f, d, out); }
static void takeBuffers(void) {
    Dl_info i; if (!dladdr((void *)VTDecompressionSessionCreate, &i)) return; const struct mach_header_64 *m = i.dli_fbase; makeBuffer = CVPixelBufferCreate;
    const struct load_command *c = (void *)(m + 1); const struct symtab_command *names = NULL; const struct dysymtab_command *more = NULL; const struct segment_command_64 *link = NULL; intptr_t slide = 0;
    for (uint32_t n = 0; n < m->ncmds; n++, c = (void *)((char *)c + c->cmdsize)) {
        if (c->cmd == LC_SYMTAB) names = (void *)c; if (c->cmd == LC_DYSYMTAB) more = (void *)c;
        if (c->cmd == LC_SEGMENT_64) { const struct segment_command_64 *g = (void *)c; if (!strcmp(g->segname, SEG_LINKEDIT)) link = g; if (!strcmp(g->segname, SEG_TEXT)) slide = (intptr_t)m - g->vmaddr; }
    }
    if (!names || !more || !link) return; const char *base = (char *)slide + link->vmaddr - link->fileoff, *text = base + names->stroff; const struct nlist_64 *symbols = (void *)(base + names->symoff); const uint32_t *which = (void *)(base + more->indirectsymoff);
    c = (void *)(m + 1); int found = 0;
    for (uint32_t n = 0; n < m->ncmds; n++, c = (void *)((char *)c + c->cmdsize)) if (c->cmd == LC_SEGMENT_64) {
        const struct segment_command_64 *g = (void *)c; const struct section_64 *s = (void *)(g + 1);
        for (uint32_t k = 0; k < g->nsects; k++, s++) if ((s->flags & SECTION_TYPE) == S_LAZY_SYMBOL_POINTERS || (s->flags & SECTION_TYPE) == S_NON_LAZY_SYMBOL_POINTERS) for (uint64_t j = 0; j < s->size / 8; j++) {
            uint32_t y = which[s->reserved1 + j]; if (y & (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS) || strcmp(text + symbols[y].n_un.n_strx, "_CVPixelBufferCreate")) continue;
            void **at = (void **)(slide + s->addr) + j; if (vm_protect(mach_task_self(), (vm_address_t)at & ~4095ul, 4096, 0, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY)) continue; *at = (void *)decoderBuffer; found++;
        }
    }
    LOG("the decoder's buffers: %d places", found);
}

#pragma mark Video

@interface SOWFrame : NSObject { @public CVPixelBufferRef pixels, shown; CMTime time; BOOL now; } @end    // shown: as BGRA
@implementation SOWFrame - (void)dealloc { CVPixelBufferRelease(pixels); CVPixelBufferRelease(shown); [super dealloc]; } @end

@interface SOWMetrics : NSObject @property unsigned long totalNumberOfVideoFrames, numberOfDroppedVideoFrames, numberOfCorruptedVideoFrames, numberOfDisplayCompositedVideoFrames, numberOfNonDisplayCompositedVideoFrames; @property double totalFrameDelay; @end
@implementation SOWMetrics - (unsigned long)totalNumberOfFrames { return self.totalNumberOfVideoFrames; } - (unsigned long)numberOfDroppedFrames { return self.numberOfDroppedVideoFrames; } - (unsigned long)numberOfCorruptedFrames { return self.numberOfCorruptedVideoFrames; } @end

@interface AVSampleBufferVideoRenderer : NSObject <SOWClocked, SOWFilmed> {
    pthread_mutex_t lock; dispatch_queue_t queue, work, asker; void (^ask)(void); dispatch_source_t timer; CMTimebaseRef base; double last;       // when a picture was shown
    NSMutableArray *waiting, *frames; CVPixelBufferRef shown; VTDecompressionSessionRef session; CMFormatDescriptionRef format; int failures, generation, sessionGeneration; unsigned long total, dropped; BOOL fresh, showing, feeding, away; struct ring ring; SOWFilm *film; id stand;  // film: where protected samples go; away: the last one went there; stand: what is shown for it
@public CALayer *layer, *told;  // not kept: the layer keeps us and clears this; told: who hears that a frame is shown, if not the layer
}
@property (nonatomic, retain) NSError *error; @property (nonatomic) long status; @property (nonatomic) BOOL preventsDisplaySleepDuringVideoPlayback, preventsAutomaticBackgroundingDuringVideoPlayback, preventsCapture, requiresFlushToResumeDecoding;
@property (nonatomic) BOOL outputObscuredDueToInsufficientExternalProtection;
@end
@implementation AVSampleBufferVideoRenderer
- (instancetype)init {
    if (!(self = [super init])) return nil;
    pthread_mutexattr_t a; pthread_mutexattr_init(&a); pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE); pthread_mutex_init(&lock, &a);
    queue = dispatch_queue_create("sow.video", NULL); work = dispatch_queue_create("sow.decode", NULL); dispatch_queue_t first = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0); dispatch_set_target_queue(queue, first); dispatch_set_target_queue(work, first); waiting = [NSMutableArray new]; frames = [NSMutableArray new]; fresh = YES;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue); __block AVSampleBufferVideoRenderer *me = self;
    dispatch_source_set_event_handler(timer, ^{ [me step]; }); dispatch_source_set_timer(timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0); dispatch_resume(timer); return self;
}
- (void)dealloc {  // work on the queue keeps us, so only the timer can still be running here
    dispatch_source_cancel(timer); dispatch_queue_t q = queue; dispatch_source_t t = timer; if (dispatch_get_current_queue() != q) dispatch_sync(q, ^{}); dispatch_release(t); dispatch_release(q); dispatch_release(work);
    [self endSession]; if (base) CFRelease(base); [ask release]; if (asker) dispatch_release(asker); [waiting release]; [frames release]; CVPixelBufferRelease(shown); emptyRing(&ring); [film release]; [stand release]; [_error release]; pthread_mutex_destroy(&lock); [super dealloc];
}
- (void)endSession { if (session) { VTDecompressionSessionWaitForAsynchronousFrames(session); VTDecompressionSessionInvalidate(session); CFRelease(session); session = NULL; } if (format) { CFRelease(format); format = NULL; } }
- (void)wake { dispatch_async(queue, ^{ [self step]; }); }
- (void)sowSetTimebase:(CMTimebaseRef)b { pthread_mutex_lock(&lock); if (b) CFRetain(b); if (base) CFRelease(base); base = b; pthread_mutex_unlock(&lock); [self wake]; }
- (void)sowClockChanged { [self wake]; }
- (void)sowSetFilm:(SOWFilm *)f { pthread_mutex_lock(&lock); [film autorelease]; film = [f retain]; pthread_mutex_unlock(&lock); }
- (NSDictionary *)recommendedPixelBufferAttributes { return @{ (id)kCVPixelBufferIOSurfacePropertiesKey: @{}, SOWForRenderer: [SOWWeak to:self] }; }
- (void)sowFilmHasRoom { [self wake]; }
- (void)sowFilmFailed:(int32_t)code { [self fail:code]; }
- (void)sowFilmShows:(id)surface { pthread_mutex_lock(&lock); [stand autorelease]; stand = [surface retain]; CVPixelBufferRelease(shown); shown = NULL; pthread_mutex_unlock(&lock); [self show]; }
- (SOWFilm *)film { pthread_mutex_lock(&lock); SOWFilm *f = away ? [[film retain] autorelease] : nil; pthread_mutex_unlock(&lock); return f; }  // only while it plays protected samples
- (CMTimebaseRef)timebase { return base; }
- (double)now { pthread_mutex_lock(&lock); double t = base ? seconds(CMTimebaseGetTime(base)) : NAN; pthread_mutex_unlock(&lock); return t; }

static BOOL marked(CMSampleBufferRef s, NSString *key) { NSArray *a = (id)CMSampleBufferGetSampleAttachmentsArray(s, false); return a.count && [a[0][key] boolValue]; }
- (void)enqueueSampleBuffer:(CMSampleBufferRef)s {
    if (!s || SOWIsNoPicture(CMSampleBufferGetImageBuffer(s))) return; pthread_mutex_lock(&lock); BOOL protected = SOWProtection(s) != NULL; if (protected && film) away = YES; SOWFilm *f = protected ? [[film retain] autorelease] : nil; if (!protected) [waiting addObject:(id)s], total++; pthread_mutex_unlock(&lock);
    if (protected) [f take:s track:0 from:self]; else [self wake];
}
static void decoded(void *me, void *info, OSStatus status, VTDecodeInfoFlags flags, CVImageBufferRef pixels, CMTime time, CMTime duration) { static int told; if ((status || !pixels) && told++ < 3) LOG("no frame: %d", (int)status); if (!status && pixels) [(id)me addFrame:pixels time:time now:info == (void *)1]; }
- (void)addFrame:(CVPixelBufferRef)p time:(CMTime)t now:(BOOL)now {
    SOWFrame *f = [[SOWFrame new] autorelease]; f->pixels = CVPixelBufferRetain(p); f->time = t; f->now = now;
    pthread_mutex_lock(&lock); NSUInteger i = frames.count; while (i && CMTimeCompare(((SOWFrame *)frames[i - 1])->time, t) > 0) i--; [frames insertObject:f atIndex:i]; pthread_mutex_unlock(&lock);
}
- (void)decode:(CMSampleBufferRef)s {
    CMTime t = SOWTimeOf(s); BOOL now = marked(s, (id)kCMSampleAttachmentKey_DisplayImmediately) || !base, hidden = marked(s, @"kCMSampleAttachmentKey_DoNotDisplay") || marked(s, @"DoNotDisplay");
    CVImageBufferRef image = CMSampleBufferGetImageBuffer(s); if (image) { if (!hidden) [self addFrame:image time:t now:now]; return; }
    CMFormatDescriptionRef f = CMSampleBufferGetFormatDescription(s); if (!f || !CMSampleBufferGetDataBuffer(s)) return;
    if (!session || !format || !CMFormatDescriptionEqual(format, f)) {
        [self endSession]; format = (void *)CFRetain(f); VTDecompressionOutputCallbackRecord c = { decoded, self };
        OSStatus e = VTDecompressionSessionCreate(NULL, f, NULL, (CFDictionaryRef)@{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) }, &c, &session);  // what is shown becomes BGRA later
        LOG("video decoder for %.4s: %d", (char *)&(FourCharCode) { CFSwapInt32(CMFormatDescriptionGetMediaSubType(f)) }, (int)e); if (e) { session = NULL; [self fail:e]; return; }
    }
    static dispatch_once_t once; dispatch_once(&once, ^{ takeBuffers(); }); forUs = YES;
    VTDecodeInfoFlags info; OSStatus e = VTDecompressionSessionDecodeFrame(session, s, hidden ? kVTDecodeFrame_DoNotOutputFrame : 0, (void *)(long)now, &info); forUs = NO; failures = e ? failures + 1 : 0; if (failures == 1) LOG("frame refused: %d", (int)e); if (failures == 10) [self fail:e];
}
- (void)fail:(OSStatus)code {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSError *e = [NSError errorWithDomain:AVFoundationErrorDomain code:-11821 userInfo:@{ NSUnderlyingErrorKey: [NSError errorWithDomain:NSOSStatusErrorDomain code:code userInfo:nil] }]; self.status = 2; self.error = e;
        [[NSNotificationCenter defaultCenter] postNotificationName:note_AVSampleBufferVideoRendererDidFailToDecodeNotification object:self userInfo:@{ note_AVSampleBufferVideoRendererDidFailToDecodeNotificationErrorKey: e }];
    });
}
- (BOOL)isReadyForMoreMediaData { SOWFilm *f = self.film; if (f) return [f roomFor:0]; pthread_mutex_lock(&lock); BOOL r = waiting.count < 30 && frames.count < 24; pthread_mutex_unlock(&lock); return r; }
- (BOOL)hasSufficientMediaDataForReliablePlaybackStart { pthread_mutex_lock(&lock); BOOL r = waiting.count + frames.count > 0 || shown || (away && [film holds:0]); pthread_mutex_unlock(&lock); return r; }

// Pictures leave at the screen's refreshes, each at the one nearest to its time: then those of a film with 60 a second stay on a screen with 144 for two
// and three refreshes in turn, and a little delay on the way to the window changes nothing.
extern double SOWNearestRefresh(double t, double *period);
// Two queues: `work` decodes ahead, `queue` shows the picture whose time has come, makes the next one ready and sleeps until then. So a picture neither
// waits for the decoding of the next, nor comes sooner because a new one has arrived. Only what is shown becomes BGRA: a film that is behind has no time
// for pictures that nobody sees.
static double until(double t, double now, double rate) {      // seconds until a picture leaves
    double period, at = CACurrentMediaTime(), wait = (t - now) / rate, then = SOWNearestRefresh(at + wait, &period); return period && fabs(wait) < 1 ? then - at : wait;
}
- (void)feed {
    pthread_mutex_lock(&lock); BOOL go = !feeding; feeding = YES; pthread_mutex_unlock(&lock); if (go) dispatch_async(work, ^{
        for (;;) @autoreleasepool {     // one for each picture: with one around all, a film that was behind kept every picture (3 MB), and freeing them stopped the decoding for seconds
            pthread_mutex_lock(&lock); int g = generation; id s = frames.count < 12 ? [[waiting firstObject] retain] : nil; if (s) [waiting removeObjectAtIndex:0]; else feeding = NO;
            void (^more)(void) = ask && waiting.count < 30 && frames.count < 24 && (!away || [film roomFor:0]) ? [ask retain] : nil; dispatch_queue_t on = asker; if (more) dispatch_retain(on); pthread_mutex_unlock(&lock);
            if (more) { dispatch_async(on, ^{ if ([self asksWith:more]) more(); }); [more release]; dispatch_release(on); }
            if (!s) break; if (g != sessionGeneration) { [self endSession]; sessionGeneration = g; } [self decode:(CMSampleBufferRef)s]; [s release]; dispatch_async(queue, ^{ [self step]; });
        }
    });
}
- (void)step { @autoreleasepool {
    double now = self.now, wait = INFINITY, rate = base ? CMTimebaseGetRate(base) : 0; SOWFrame *f = nil; pthread_mutex_lock(&lock); int g = generation;
    while (frames.count) {
        SOWFrame *n = frames[0]; double t = seconds(n->time), left = n->now || isnan(now) || isnan(t) ? 0 : rate > 0 ? until(t, now, rate) : t - now; if (left > (rate > 0 ? 0.0005 : 0.002) && (f || !fresh)) { if (rate > 0) wait = left; break; }
        if (f) dropped++; f = [[n retain] autorelease]; [frames removeObjectAtIndex:0];
        if (left < -0.05 && rate > 0 && waiting.count && wall() - last < (fresh ? 0.5 : 0.1)) { dropped++; f = nil; continue; }      // on the way to the right place, or far behind: not a film played too fast
        if (fresh) { fresh = NO; if (left > 0) { if (frames.count && rate > 0) wait = until(seconds(((SOWFrame *)frames[0])->time), now, rate); break; } }
    }
    pthread_mutex_unlock(&lock); [self feed];
    if (f) {
        LOG("picture %.3f at %.3f, wall %.4f, %d waiting, %d ready", seconds(f->time), now, CACurrentMediaTime(), (int)waiting.count, (int)frames.count);
        CVPixelBufferRef b = f->shown ? CVPixelBufferRetain(f->shown) : copyAsBGRA(f->pixels, &ring); if (!b) LOG("frame not usable"); pthread_mutex_lock(&lock); if (b && g == generation) { CVPixelBufferRelease(shown); shown = CVPixelBufferRetain(b); last = wall(); } pthread_mutex_unlock(&lock);
        CVPixelBufferRelease(b); if (b) [self show];
        pthread_mutex_lock(&lock); f = rate > 0 && frames.count ? [[frames[0] retain] autorelease] : nil; pthread_mutex_unlock(&lock);
        if (f && !f->shown) { double began = CACurrentMediaTime(); f->shown = copyAsBGRA(f->pixels, &ring); wait -= CACurrentMediaTime() - began; }
    }
    dispatch_source_set_timer(timer, isinf(wait) ? DISPATCH_TIME_FOREVER : dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(wait, 0.0002) * 1e9)), DISPATCH_TIME_FOREVER, 200000);
} }
- (BOOL)asksWith:(id)block { pthread_mutex_lock(&lock); BOOL r = ask == block; pthread_mutex_unlock(&lock); return r; }
- (void)show {  // layers belong to the main thread; if it is busy, frames in between are left out
    pthread_mutex_lock(&lock); BOOL go = !showing; showing = YES; pthread_mutex_unlock(&lock); if (!go) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        pthread_mutex_lock(&lock); showing = NO; CVPixelBufferRef p = CVPixelBufferRetain(shown); id s = p ? nil : [[stand retain] autorelease]; CALayer *l = [layer retain], *o = [told ?: layer retain]; pthread_mutex_unlock(&lock);
        if ((p || s) && l) { [CATransaction begin]; [CATransaction setDisableActions:YES]; l.contents = p ? (id)CVPixelBufferGetIOSurface(p) : s; [CATransaction commit]; if ([o respondsToSelector:@selector(sowDidShow)]) [o performSelector:@selector(sowDidShow)]; }
        CVPixelBufferRelease(p); [l release]; [o release];
    });
}
- (void)flush { LOG("flush at %.3f", self.now); [self.film flush:0]; pthread_mutex_lock(&lock); away = NO; [waiting removeAllObjects]; [frames removeAllObjects]; generation++; fresh = YES; last = wall(); CALayer *l = [layer retain]; pthread_mutex_unlock(&lock); dispatch_async(dispatch_get_main_queue(), ^{ if ([l respondsToSelector:@selector(sowDidFlush)]) [l performSelector:@selector(sowDidFlush)]; [l release]; }); if (self.error) { self.error = nil; self.status = 0; } [self wake]; }
- (void)flushWithRemovalOfDisplayedImage:(BOOL)remove completionHandler:(void (^)(void))done {
    [self flush]; if (remove) { pthread_mutex_lock(&lock); CVPixelBufferRelease(shown); shown = NULL; [stand autorelease]; stand = nil; pthread_mutex_unlock(&lock); }
    dispatch_async(dispatch_get_main_queue(), ^{ if (remove) layer.contents = nil; if (done) done(); });
}
- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)q usingBlock:(void (^)(void))block {
    pthread_mutex_lock(&lock); id old = ask; dispatch_queue_t oldQueue = asker; ask = [block copy]; dispatch_retain(asker = q); pthread_mutex_unlock(&lock); [old release]; if (oldQueue) dispatch_release(oldQueue); [self wake];
}
- (void)stopRequestingMediaData { pthread_mutex_lock(&lock); id old = ask; ask = nil; pthread_mutex_unlock(&lock); [old autorelease]; }
- (void)sowSetLayer:(CALayer *)l owner:(CALayer *)o { pthread_mutex_lock(&lock); layer = l; told = o; BOOL some = shown || stand; pthread_mutex_unlock(&lock); if (l && some) [self show]; }
- (CVPixelBufferRef)copyDisplayedPixelBuffer { pthread_mutex_lock(&lock); CVPixelBufferRef p = CVPixelBufferRetain(shown); pthread_mutex_unlock(&lock); return p; }        // while the asker keeps it, the ring leaves it alone
- (id)videoPerformanceMetrics { SOWMetrics *m = [[SOWMetrics new] autorelease]; pthread_mutex_lock(&lock); m.totalNumberOfVideoFrames = total + (film ? film->pictures + film->dropped : 0); m.numberOfDroppedVideoFrames = dropped + (film ? film->dropped : 0); pthread_mutex_unlock(&lock); return m; }
- (void)loadVideoPerformanceMetricsWithCompletionHandler:(void (^)(id))done { done(self.videoPerformanceMetrics); }
- (NSMethodSignature *)methodSignatureForSelector:(SEL)s { NSMethodSignature *m = [super methodSignatureForSelector:s]; if (!m) { LOG("video renderer: %s is missing", sel_getName(s)); m = [NSMethodSignature signatureWithObjCTypes:"@@:@@@@"]; } return m; }
- (void)expectMinimumUpcomingSampleBufferPresentationTime:(CMTime)t {} - (void)expectMonotonicallyIncreasingUpcomingSampleBufferPresentationTimes {} - (void)resetUpcomingSampleBufferPresentationTimeExpectations {}      // hints that allow showing a picture earlier
- (void)forwardInvocation:(NSInvocation *)i { void *none = NULL; [i setReturnValue:&none]; }
@end

@interface SOWDisplayLayer : AVSampleBufferDisplayLayer <SOWClocked> { AVSampleBufferVideoRenderer *renderer; BOOL ready; } @end
@implementation SOWDisplayLayer
- (instancetype)init { if ((self = [super init])) { renderer = [AVSampleBufferVideoRenderer new]; renderer->layer = self; self.contentsGravity = kCAGravityResizeAspect; self.opaque = NO; } return self; }
- (void)dealloc { renderer->layer = nil; [renderer release]; renderer = nil; [super dealloc]; }        // super stops the renderer once more
- (id)sampleBufferRenderer { return renderer; }
- (void)setVideoGravity:(NSString *)g { [super setVideoGravity:g]; self.contentsGravity = [g isEqualToString:AVLayerVideoGravityResize] ? kCAGravityResize : [g isEqualToString:AVLayerVideoGravityResizeAspectFill] ? kCAGravityResizeAspectFill : kCAGravityResizeAspect; }
- (BOOL)isReadyForDisplay { return ready; }
- (void)sowDidShow { if (ready) return; [self willChangeValueForKey:@"readyForDisplay"]; ready = YES; [self didChangeValueForKey:@"readyForDisplay"]; [[NSNotificationCenter defaultCenter] postNotificationName:note_AVSampleBufferDisplayLayerReadyForDisplayDidChangeNotification object:self]; }
- (void)sowDidFlush { if (!ready) return; [self willChangeValueForKey:@"readyForDisplay"]; ready = NO; [self didChangeValueForKey:@"readyForDisplay"]; }  // WebKit ends a seek at the next frame that makes it ready
- (void)sowSetTimebase:(CMTimebaseRef)b { [renderer sowSetTimebase:b]; }
- (void)sowClockChanged { [renderer sowClockChanged]; }
- (void)sowSetFilm:(SOWFilm *)f { [renderer sowSetFilm:f]; }
- (void)setControlTimebase:(CMTimebaseRef)b { [renderer sowSetTimebase:b]; }
- (CMTimebaseRef)controlTimebase { return renderer.timebase; }
- (CMTimebaseRef)timebase { return renderer.timebase; }
- (void)enqueueSampleBuffer:(CMSampleBufferRef)s { [renderer enqueueSampleBuffer:s]; }
- (void)flush { [renderer flush]; }
- (NSDictionary *)recommendedPixelBufferAttributes { return renderer.recommendedPixelBufferAttributes; }
- (void)flushAndRemoveImage { [renderer flushWithRemovalOfDisplayedImage:YES completionHandler:nil]; }
- (void)flushWithRemovalOfDisplayedImage:(BOOL)r completionHandler:(void (^)(void))d { [renderer flushWithRemovalOfDisplayedImage:r completionHandler:d]; }
- (BOOL)isReadyForMoreMediaData { return renderer.isReadyForMoreMediaData; }
- (BOOL)hasSufficientMediaDataForReliablePlaybackStart { return renderer.hasSufficientMediaDataForReliablePlaybackStart; }
- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)q usingBlock:(void (^)(void))b { [renderer requestMediaDataWhenReadyOnQueue:q usingBlock:b]; }
- (void)stopRequestingMediaData { [renderer stopRequestingMediaData]; }
- (CVPixelBufferRef)copyDisplayedPixelBuffer { return [renderer copyDisplayedPixelBuffer]; }
- (id)videoPerformanceMetrics { return renderer.videoPerformanceMetrics; }
- (NSError *)error { return renderer.error; }
- (AVQueuedSampleBufferRenderingStatus)status { return renderer.status; }
- (BOOL)requiresFlushToResumeDecoding { return NO; }
- (BOOL)outputObscuredDueToInsufficientExternalProtection { return NO; }
@end

#pragma mark Sound

#define RATE 48000
struct sound { struct sound *next; double time; long frames; float s[]; };  // stereo
@interface SOWAudioRenderer : AVSampleBufferAudioRenderer <SOWClocked, SOWFilmed> {
    pthread_mutex_t lock; dispatch_queue_t queue, asker; void (^ask)(void); dispatch_source_t timer; CMTimebaseRef base; NSMutableArray *waiting; AudioConverterRef converter; CMFormatDescriptionRef format;
    struct sound *first, *last; double expected, playhead; AudioUnit unit; BOOL running, noDevice; float loud; BOOL quiet; int generation, seen; const uint8_t *input; const AudioStreamPacketDescription *packets; long inputPackets, given; size_t packetSize, inputSize; AudioStreamPacketDescription one; SOWFilm *film; BOOL away;
}
@property (nonatomic, retain) NSError *error; @property (nonatomic, copy) NSString *audioTimePitchAlgorithm, *audioOutputDeviceUniqueID; @property (nonatomic) long status;
@end
@implementation SOWAudioRenderer
@synthesize error = myError, audioTimePitchAlgorithm = pitch, audioOutputDeviceUniqueID = device, status = myStatus;
- (instancetype)init {
    if (!(self = [super init])) return nil; pthread_mutex_init(&lock, NULL); queue = dispatch_queue_create("sow.sound", NULL); waiting = [NSMutableArray new]; loud = 1; expected = NAN; playhead = NAN;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue); __block SOWAudioRenderer *me = self; dispatch_source_set_event_handler(timer, ^{ [me step]; });
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 50000000, 5000000); dispatch_resume(timer); return self;
}
- (void)dealloc {
    dispatch_source_cancel(timer); if (dispatch_get_current_queue() != queue) dispatch_sync(queue, ^{}); [self stopUnit]; dispatch_release(timer); dispatch_release(queue); [self drop]; if (converter) AudioConverterDispose(converter);
    if (format) CFRelease(format); if (base) CFRelease(base); [ask release]; if (asker) dispatch_release(asker); [waiting release]; [myError release]; [pitch release]; [device release]; [film release]; pthread_mutex_destroy(&lock); queue = NULL; [super dealloc];
}
- (void)drop { while (first) { struct sound *n = first->next; free(first); first = n; } last = NULL; }
- (void)stopUnit { if (unit) { AudioOutputUnitStop(unit); AudioUnitUninitialize(unit); AudioComponentInstanceDispose(unit); unit = NULL; } running = NO; }
- (void)wake { dispatch_async(queue, ^{ [self step]; }); }
- (void)sowSetTimebase:(CMTimebaseRef)b { pthread_mutex_lock(&lock); if (b) CFRetain(b); if (base) CFRelease(base); base = b; pthread_mutex_unlock(&lock); [self wake]; }
- (void)sowClockChanged { [self wake]; }
- (CMTimebaseRef)timebase { return base; }
- (void)sowSetFilm:(SOWFilm *)f { pthread_mutex_lock(&lock); [film autorelease]; film = [f retain]; pthread_mutex_unlock(&lock); }
- (void)sowFilmHasRoom { [self wake]; }
- (void)sowFilmFailed:(int32_t)code { self.status = 2; self.error = [NSError errorWithDomain:AVFoundationErrorDomain code:-11821 userInfo:nil]; }
- (void)sowFilmShows:(id)surface {}
- (SOWFilm *)film { pthread_mutex_lock(&lock); SOWFilm *f = away ? [[film retain] autorelease] : nil; pthread_mutex_unlock(&lock); return f; }  // only while it plays protected samples
- (float)volume { return loud; } - (void)setVolume:(float)v { loud = v; [self.film setLoud:quiet ? 0 : loud]; } - (BOOL)isMuted { return quiet; } - (void)setMuted:(BOOL)m { quiet = m; [self.film setLoud:quiet ? 0 : loud]; }
- (void)enqueueSampleBuffer:(CMSampleBufferRef)s {
    if (!s) return; pthread_mutex_lock(&lock); BOOL protected = SOWProtection(s) != NULL, first = protected && !away; if (protected && film) away = YES; SOWFilm *f = protected ? [[film retain] autorelease] : nil; if (!protected) [waiting addObject:(id)s]; pthread_mutex_unlock(&lock);
    if (first) [f setLoud:quiet ? 0 : loud]; if (protected) [f take:s track:1 from:self]; else [self wake];
}

static OSStatus feed(AudioConverterRef c, UInt32 *n, AudioBufferList *out, AudioStreamPacketDescription **d, void *info) {
    SOWAudioRenderer *me = info; long left = me->inputPackets - me->given; if (left <= 0) { *n = 0; return 1; }  // "no more for now"
    if (me->packets) {
        const AudioStreamPacketDescription *p = me->packets + me->given; out->mBuffers[0].mData = (void *)(me->input + p->mStartOffset); out->mBuffers[0].mDataByteSize = p->mDataByteSize;
        me->one = (AudioStreamPacketDescription) { 0, p->mVariableFramesInPacket, p->mDataByteSize }; if (d) *d = &me->one; *n = 1; me->given++;
    } else { long k = MIN(left, *n); out->mBuffers[0].mData = (void *)(me->input + me->given * me->packetSize); out->mBuffers[0].mDataByteSize = k * me->packetSize; *n = k; me->given += k; }
    return 0;
}
- (void)decode:(CMSampleBufferRef)s {
    CMFormatDescriptionRef f = CMSampleBufferGetFormatDescription(s); const AudioStreamBasicDescription *in = CMAudioFormatDescriptionGetStreamBasicDescription(f); CMBlockBufferRef b = CMSampleBufferGetDataBuffer(s); char *bytes; size_t size;
    if (!in || !b || CMBlockBufferGetDataPointer(b, 0, NULL, &size, &bytes)) { static BOOL told; if (!told) { told = YES; LOG("sound without data: format %d, buffer %d", in != NULL, b != NULL); } return; }
    if (!converter || !format || !CMFormatDescriptionEqual(format, f)) {
        if (converter) AudioConverterDispose(converter); converter = NULL; if (format) CFRelease(format); format = (void *)CFRetain(f);
        AudioStreamBasicDescription out = { RATE, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked, 8, 1, 8, 2, 32 }; OSStatus e = AudioConverterNew(in, &out, &converter);
        size_t n = 0; const void *cookie = CMAudioFormatDescriptionGetMagicCookie(f, &n); if (!e && n) AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, n, cookie);
        LOG("sound decoder for %.4s, %g Hz, %u channels, cookie of %zu bytes: %d", (char *)&(FourCharCode) { CFSwapInt32(in->mFormatID) }, in->mSampleRate, (unsigned)in->mChannelsPerFrame, n, (int)e);
        if (e) { converter = NULL; self.status = 2; self.error = [NSError errorWithDomain:AVFoundationErrorDomain code:-11821 userInfo:nil]; return; }
    }
    double t = seconds(SOWTimeOf(s)); if (isnan(expected) || fabs(t - expected) > 0.1) { if (!isnan(expected)) AudioConverterReset(converter); expected = t; }
    CMItemCount n; packets = SOWPackets(s, &n); input = (void *)bytes; inputSize = size; given = 0; packetSize = in->mBytesPerPacket ?: in->mBytesPerFrame ?: 1; inputPackets = packets ? n : in->mFormatID == kAudioFormatLinearPCM ? size / packetSize : 0;
    if (!packets && !inputPackets) {  // one packet after the other, told apart by the sample sizes
        n = CMSampleBufferGetNumSamples(s); AudioStreamPacketDescription *p = calloc(n, sizeof *p); size_t at = 0; size_t (*sizeAt)(CMSampleBufferRef, CMItemIndex) = SOWMediaSymbol("CMSampleBufferGetSampleSize");
        for (CMItemCount i = 0; i < n; i++) { p[i].mStartOffset = at; p[i].mDataByteSize = sizeAt(s, i); at += p[i].mDataByteSize; } if (at <= size) { packets = p; inputPackets = n; [NSData dataWithBytesNoCopy:p length:n * sizeof *p freeWhenDone:YES]; } else free(p);
    }
    while (converter) {
        UInt32 want = 4096; struct sound *c = malloc(sizeof *c + want * 8); AudioBufferList list = { 1, { { 2, want * 8, c->s } } }; OSStatus e = AudioConverterFillComplexBuffer(converter, feed, self, &want, &list, NULL);
        if (!want) { free(c); break; } c = realloc(c, sizeof *c + want * 8); c->next = NULL; c->time = expected; c->frames = want; expected += want / (double)RATE;
        pthread_mutex_lock(&lock); if (last) last->next = c; else first = c; last = c; pthread_mutex_unlock(&lock); if (e) break;
    }
}
- (double)ahead { pthread_mutex_lock(&lock); double now = base ? seconds(CMTimebaseGetTime(base)) : 0, end = last ? last->time + last->frames / (double)RATE : now; pthread_mutex_unlock(&lock); return isnan(now) ? 0 : end - now; }
- (BOOL)isReadyForMoreMediaData { SOWFilm *f = self.film; if (f) return [f roomFor:1]; double a = self.ahead; pthread_mutex_lock(&lock); BOOL r = waiting.count < 100 && a < 3; pthread_mutex_unlock(&lock); return r; }
- (BOOL)hasSufficientMediaDataForReliablePlaybackStart { return self.ahead > 0.1 || [self.film holds:1]; }
// Pulls the sound for the clock's time, so that it stays with the picture; at another rate it is read faster or slower.
static OSStatus play(void *info, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *stamp, UInt32 bus, UInt32 frames, AudioBufferList *out) {
    SOWAudioRenderer *me = info; float *to = out->mBuffers[0].mData; memset(to, 0, out->mBuffers[0].mDataByteSize); pthread_mutex_lock(&me->lock);
    double rate = me->base ? CMTimebaseGetRate(me->base) : 0, now = me->base ? seconds(CMTimebaseGetTime(me->base)) : NAN; float gain = me->quiet ? 0 : me->loud;
    uint64_t host = mach_absolute_time(); if (stamp && stamp->mFlags & kAudioTimeStampHostTimeValid && stamp->mHostTime > host) now += rate * MIN(0.5, AudioConvertHostTimeToNanos(stamp->mHostTime - host) / 1e9);  // when it will be heard
    if (rate > 0 && !isnan(now)) {
        if (isnan(me->playhead) || fabs(me->playhead - now) > 0.1) me->playhead = now; struct sound *c = me->first;
        for (UInt32 i = 0; i < frames; i++, me->playhead += rate / RATE) {
            while (c && me->playhead >= c->time + c->frames / (double)RATE) c = c->next; if (!c) break; double at = (me->playhead - c->time) * RATE; if (at < 0) continue;
            long k = at; float x = at - k; const float *a = c->s + k * 2, *b = k + 1 < c->frames ? a + 2 : a; to[i * 2] = gain * (a[0] + (b[0] - a[0]) * x); to[i * 2 + 1] = gain * (a[1] + (b[1] - a[1]) * x);
        }
    } else me->playhead = NAN;
    pthread_mutex_unlock(&me->lock); return 0;
}
- (void)startUnit {
    AudioComponentDescription d = { kAudioUnitType_Output, kAudioUnitSubType_DefaultOutput, kAudioUnitManufacturer_Apple, 0, 0 }; AudioComponent c = AudioComponentFindNext(NULL, &d); OSStatus e = c ? AudioComponentInstanceNew(c, &unit) : -1;
    AudioStreamBasicDescription f = { RATE, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked, 8, 1, 8, 2, 32 }; AURenderCallbackStruct r = { play, self };
    if (!e) e = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f); if (!e) e = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &r, sizeof r);
    if (!e) e = AudioUnitInitialize(unit); SOWSoundBuffer(2048); if (!e) e = AudioOutputUnitStart(unit); LOG("sound output: %d", (int)e); if (e) { if (unit) AudioComponentInstanceDispose(unit); unit = NULL; noDevice = YES; } else running = YES;
}
- (void)step { @autoreleasepool {
    pthread_mutex_lock(&lock); int g = generation; pthread_mutex_unlock(&lock); if (g != seen) { seen = g; expected = NAN; if (converter) AudioConverterReset(converter); }
    while (self.ahead < 2) { pthread_mutex_lock(&lock); id s = g == generation ? [[waiting firstObject] retain] : nil; if (s) [waiting removeObjectAtIndex:0]; pthread_mutex_unlock(&lock); if (!s) break; [self decode:(CMSampleBufferRef)s]; [s release]; }
    pthread_mutex_lock(&lock); double rate = base ? CMTimebaseGetRate(base) : 0, now = base ? seconds(CMTimebaseGetTime(base)) : NAN;
    while (first && !isnan(now) && first->time + first->frames / (double)RATE < now - 0.5) { struct sound *n = first->next; free(first); first = n; if (!n) last = NULL; }
    void (^more)(void) = ask && waiting.count < 100 && (!away || [film roomFor:1]) ? [ask retain] : nil; dispatch_queue_t on = asker; if (more) dispatch_retain(on); BOOL sound = first != NULL; pthread_mutex_unlock(&lock);
    if (rate > 0 && sound && !unit && !noDevice) [self startUnit]; else if (rate <= 0 && unit) [self stopUnit];
    if (more) { if (self.ahead < 3) dispatch_async(on, ^{ pthread_mutex_lock(&lock); BOOL go = ask == more; pthread_mutex_unlock(&lock); if (go) more(); }); [more release]; dispatch_release(on); }
} }
- (void)flush { [self.film flush:1]; pthread_mutex_lock(&lock); away = NO; [waiting removeAllObjects]; [self drop]; generation++; playhead = NAN; pthread_mutex_unlock(&lock); [self wake]; }
- (void)flushFromSourceTime:(CMTime)t completionHandler:(void (^)(BOOL))done { [self flush]; if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(YES); }); }
- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)q usingBlock:(void (^)(void))block {
    pthread_mutex_lock(&lock); id old = ask; dispatch_queue_t oldQueue = asker; ask = [block copy]; dispatch_retain(asker = q); pthread_mutex_unlock(&lock); [old release]; if (oldQueue) dispatch_release(oldQueue); [self wake];
}
- (void)stopRequestingMediaData { if (!queue) return; pthread_mutex_lock(&lock); id old = ask; ask = nil; pthread_mutex_unlock(&lock); [old autorelease]; }
@end

#pragma mark The clock

@interface SOWObserver : NSObject { @public dispatch_queue_t queue; dispatch_source_t timer; void (^periodic)(CMTime); void (^boundary)(void); double interval, before; NSArray *times; BOOL dead; } @end
@implementation SOWObserver
- (void)dealloc { dispatch_source_cancel(timer); dispatch_release(timer); dispatch_release(queue); [periodic release]; [boundary release]; [times release]; [super dealloc]; }
@end
@interface SOWSynchronizer : AVSampleBufferRenderSynchronizer <SOWFilmClock> { CMTimebaseRef base; NSMutableArray *all, *observers; SOWFilm *film; } @end
@implementation SOWSynchronizer
- (instancetype)init { if ((self = [super init])) { all = [NSMutableArray new]; observers = [NSMutableArray new]; CMTimebaseCreateWithMasterClock(NULL, CMClockGetHostTimeClock(), &base); SOWSetTimebase(base, 0, kCMTimeZero, kCMTimeInvalid); film = [[SOWFilm alloc] initWithClock:self timebase:base]; } return self; }
- (void)dealloc { for (id r in all) [r sowSetTimebase:NULL], [r sowSetFilm:nil]; [film release]; for (SOWObserver *o in observers) o->dead = YES, dispatch_source_set_timer(o->timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0); [all release]; [observers release]; CFRelease(base); [super dealloc]; }
- (CMTimebaseRef)timebase { return base; }
- (CMTime)currentTime { return CMTimebaseGetTime(base); }
- (float)rate { return CMTimebaseGetRate(base); }
- (void)setRate:(float)r { [self setRate:r time:kCMTimeInvalid atHostTime:kCMTimeInvalid]; }
- (void)setRate:(float)r time:(CMTime)t { [self setRate:r time:t atHostTime:kCMTimeInvalid]; }
- (void)setRate:(float)r time:(CMTime)t atHostTime:(CMTime)h { LOG("clock: rate %g at %g", r, seconds(t)); if (![film setRate:r time:t]) [self sowRun:r time:t host:h]; }
- (void)sowRun:(double)r time:(CMTime)t host:(CMTime)h {
    SOWSetTimebase(base, r, t, h); NSArray *each; @synchronized (self) { each = [[all copy] autorelease]; } for (id<SOWClocked> x in each) [x sowClockChanged];
    @synchronized (self) { each = [[observers copy] autorelease]; } for (SOWObserver *o in each) [self schedule:o told:YES];
}
- (NSArray *)renderers { @synchronized (self) { return [[all copy] autorelease]; } }
- (void)addRenderer:(id)r { @synchronized (self) { if ([all containsObject:r]) return; [all addObject:r]; } [r sowSetTimebase:base]; [r sowSetFilm:film]; }
- (void)removeRenderer:(id)r atTime:(CMTime)t completionHandler:(void (^)(BOOL))done {
    BOOL had; @synchronized (self) { had = [all containsObject:r]; if (had) { [[r retain] autorelease]; [all removeObject:r]; } } if (had) { [r sowSetTimebase:NULL]; [r sowSetFilm:nil]; } if (done) { done = [[done copy] autorelease]; dispatch_async(dispatch_get_main_queue(), ^{ done(had); }); }
}
// Periodic observers are also told when the clock jumps, starts or stops; boundary observers only when playing passes a time.
- (void)schedule:(SOWObserver *)o told:(BOOL)tell {
    double now = seconds(CMTimebaseGetTime(base)), rate = CMTimebaseGetRate(base), next = INFINITY; @synchronized (o) { if (tell) o->before = now; }
    if (o->periodic) next = (floor(now / o->interval + 1e-6) + 1) * o->interval; else for (NSValue *v in o->times) { double t = seconds([v CMTimeValue]); if (t > now - 1e-4 && t < next) next = t; }
    double wait = rate > 0 ? (next - now) / rate : INFINITY; dispatch_source_set_timer(o->timer, isfinite(wait) && wait < 1e6 ? dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(wait, 0.0005) * 1e9)) : DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 500000);
    if (tell && o->periodic) { CMTime t = CMTimebaseGetTime(base); dispatch_async(o->queue, ^{ if (!o->dead) o->periodic(t); }); }
}
- (id)observe:(SOWObserver *)o on:(dispatch_queue_t)q {
    dispatch_retain(o->queue = q ?: dispatch_get_main_queue()); o->timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, o->queue); __block SOWSynchronizer *me = self; __block SOWObserver *x = o; o->before = seconds(CMTimebaseGetTime(base));
    dispatch_source_set_event_handler(o->timer, ^{
        if (x->dead) return; [[x retain] autorelease]; CMTime t = CMTimebaseGetTime(me->base); double now = seconds(t) + 0.001, from; @synchronized (x) { from = x->before; x->before = now; }
        BOOL passed = NO; for (NSValue *v in x->times) { double b = seconds([v CMTimeValue]); passed |= b >= from - 0.001 && b <= now; } [me schedule:x told:NO]; if (x->periodic) x->periodic(t); else if (passed) x->boundary();
    });
    @synchronized (self) { [observers addObject:o]; } [self schedule:o told:NO]; dispatch_resume(o->timer); return o;
}
- (id)addPeriodicTimeObserverForInterval:(CMTime)i queue:(dispatch_queue_t)q usingBlock:(void (^)(CMTime))b { SOWObserver *o = [[SOWObserver new] autorelease]; o->interval = MAX(seconds(i), 0.001); o->periodic = [b copy]; return [self observe:o on:q]; }
- (id)addBoundaryTimeObserverForTimes:(NSArray *)t queue:(dispatch_queue_t)q usingBlock:(void (^)(void))b { SOWObserver *o = [[SOWObserver new] autorelease]; o->times = [t copy]; o->boundary = [b copy]; return [self observe:o on:q]; }
- (void)removeTimeObserver:(SOWObserver *)o { if (![o isKindOfClass:[SOWObserver class]]) return; [[o retain] autorelease]; o->dead = YES; dispatch_source_set_timer(o->timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0); @synchronized (self) { [observers removeObjectIdenticalTo:o]; } }
@end

// Whoever makes one of Darling's classes gets ours, which is a subclass, so checks for the kind of an object still hold.
static void stand(NSString *theirs, Class ours) {
    Class c = NSClassFromString(theirs), meta = object_getClass(c); SEL s = @selector(allocWithZone:); IMP old = class_getMethodImplementation(meta, s);
    IMP new = imp_implementationWithBlock(^id(Class me, void *zone) { return ((id (*)(Class, SEL, void *))old)(me == c ? ours : me, s, zone); }); class_replaceMethod(meta, s, new, "@@:^v");
    SEL a = @selector(alloc); class_replaceMethod(meta, a, imp_implementationWithBlock(^id(Class me) { return [me allocWithZone:NULL]; }), "@@:");
}
__attribute__((constructor)) static void start(void) {
    stand(@"AVSampleBufferDisplayLayer", [SOWDisplayLayer class]); stand(@"AVSampleBufferAudioRenderer", [SOWAudioRenderer class]); stand(@"AVSampleBufferRenderSynchronizer", [SOWSynchronizer class]);
}
