// AVPlayerItem: hands the samples of a film to the renderers as its clock needs them, seeks, and tells how far it is
// loaded.
#import "films.h"

@implementation SOWItemTrack

- (void)dealloc {
    [track release];
    [super dealloc];
}

- (id)assetTrack {
    return track;
}

- (BOOL)isEnabled {
    return enabled;
}

- (void)setEnabled:(BOOL)e {
    enabled = e;
    if (item) {
        for (int i = 0; i < item->count; i++) {
            if (item->feeds[i].t == track && !track->video)
                [item->feeds[i].renderer setMuted:!e || (item->player && item->player->quiet)];
        }
    }
}

- (float)currentVideoFrameRate {
    return track->video ? [track nominalFrameRate] : 0;
}

ALSO(@"AVPlayerItemTrack");
MISSING("item track");

@end

@implementation SOWItem
@synthesize status, error, tracks, loadedTimeRanges, seekableTimeRanges, presentationSize, duration,
    playbackLikelyToKeepUp, playbackBufferFull, playbackBufferEmpty, hasEnabledAudio, hasEnabledVideo,
    canPlayFastForward, canPlayFastReverse;

+ (id)playerItemWithAsset:(id)a {
    return [[[self alloc] initWithAsset:a] autorelease];
}

- (id)initWithURL:(NSURL *)u {
    SOWAsset *a = [[[SOWAsset alloc] initWithURL:u options:nil] autorelease];
    return [self initWithAsset:a];
}

- (id)initWithAsset:(id)a automaticallyLoadedAssetKeys:(id)k {
    return [self initWithAsset:a];
}

- (id)initWithAsset:(SOWAsset *)a {
    if ((self = [super init])) {
        asset = [a retain];
        dispatch_retain(work = asset->file->work);
        duration = a->state == 1 ? [a duration] : kCMTimeIndefinite;
        playbackBufferEmpty = YES;
        tracks = [@[] retain];
        loadedTimeRanges = [@[] retain];
        seekableTimeRanges = [@[] retain];
        outputs = [NSMutableArray new];
        target = NAN;
    }
    return self;
}

- (void)dealloc {
    if (timer) {
        dispatch_source_cancel(timer);
        dispatch_release(timer);
    }
    for (SOWItemTrack *t in tracks)
        t->item = nil;
    for (int i = 0; i < count; i++) {
        [feeds[i].renderer stopRequestingMediaData];
        [feeds[i].renderer release];
    }
    [clock release];
    [asset release];
    [error release];
    [tracks release];
    [loadedTimeRanges release];
    [seekableTimeRanges release];
    [sought release];
    [pitch release];
    [outputs release];
    dispatch_release(work);
    [super dealloc];
}

// Darling's own setters for observed structs pass on garbage.
+ (BOOL)automaticallyNotifiesObserversForKey:(NSString *)k {
    return ![k isEqual:@"duration"] && ![k isEqual:@"presentationSize"] &&
           [super automaticallyNotifiesObserversForKey:k];
}

- (void)setDuration:(CMTime)t {
    [self willChangeValueForKey:@"duration"];
    duration = t;
    [self didChangeValueForKey:@"duration"];
}

- (void)setPresentationSize:(CGSize)s {
    [self willChangeValueForKey:@"presentationSize"];
    presentationSize = s;
    [self didChangeValueForKey:@"presentationSize"];
}

- (id)asset {
    return asset;
}

- (id)valueForKey:(NSString *)k {
    return [k isEqual:@"duration"]           ? [NSValue valueWithCMTime:duration]
           : [k isEqual:@"presentationSize"] ? [NSValue valueWithSize:NSSizeFromCGSize(presentationSize)]
                                             : [super valueForKey:k];
}

- (double)now {
    double t = seconds([clock currentTime]);
    return isnan(t) ? 0 : t;
}

- (CMTime)currentTime {
    double t = target, end = asset->movie ? asset->movie->length : 0;
    if (isnan(t)) t = self.now;
    return CMTimeMakeWithSeconds(MAX(0, isfinite(end) ? MIN(t, end) : t), 1000000);
}

- (CMTimebaseRef)timebase {
    return [clock timebase];
}

- (void)setAudioTimePitchAlgorithm:(NSString *)a {
    [pitch autorelease];
    pitch = [a copy];
    for (int i = 0; i < count; i++)
        if (!feeds[i].t->video) [feeds[i].renderer setAudioTimePitchAlgorithm:a];
}

- (NSString *)audioTimePitchAlgorithm {
    return pitch;
}

- (void)addOutput:(id)o {
    [outputs addObject:o];
    if ([o respondsToSelector:@selector(sowSetItem:)]) [o performSelector:@selector(sowSetItem:) withObject:self];
}

- (void)removeOutput:(id)o {
    if ([o respondsToSelector:@selector(sowSetItem:)]) [o performSelector:@selector(sowSetItem:) withObject:nil];
    [outputs removeObject:o];
}

- (NSArray *)outputs {
    return outputs;
}

- (void)addMediaDataCollector:(id)c {
}

- (void)removeMediaDataCollector:(id)c {
}

- (void)selectMediaOption:(id)o inMediaSelectionGroup:(id)g {
}

- (id)selectedMediaOptionInMediaSelectionGroup:(id)g {
    return nil;
}

- (id)currentDate {
    return nil;
}

- (id)accessLog {
    return nil;
}

- (double)seekableTimeRangesLastModifiedTime {
    return 0;
}

- (double)liveUpdateInterval {
    return asset->stream && asset->stream->live ? asset->stream->target : 0;
}

- (CVPixelBufferRef)sowShown {
    for (int i = 0; i < count; i++)
        if (feeds[i].t->video) return (CVPixelBufferRef)[(id)[feeds[i].renderer copyDisplayedPixelBuffer] autorelease];
    return NULL;
}

// The player has us now: read the film's description, then feed the renderers ten times a second and whenever
// something was loaded.
- (void)sowStart:(SOWPlayer *)p {
    player = p;
    clock = [p->clock retain];
    if (asset->state == 1 && pthread_main_np()) {
        [self begin:NO];
        return;
    }
    [self retain];
    dispatch_async(work, ^{
        @autoreleasepool {
            void (^go)(void) = ^{
                if (clock) [self begin:YES];
                [self release];
            };
            if (asset->state) {
                go();
            } else {
                [asset->first release];
                asset->first = [go copy];
                [asset loadValuesAsynchronouslyForKeys:@[ @"tracks" ] completionHandler:nil];
            }
        }
    });
}

- (void)begin:(BOOL)late {
    if (asset->state != 1) {
        NSError *e = asset->error;
        onMain(^{
            self.error = e;
            self.status = 2;
        });
        return;
    }
    NSMutableArray *all = [NSMutableArray array];
    BOOL sound = NO, picture = NO;
    CGSize size = CGSizeZero;
    for (SOWMovieTrack *t in asset->movie->tracks) {
        BOOL *had = t->video ? &picture : &sound;
        SOWItemTrack *x = [[SOWItemTrack new] autorelease];
        x->track = [t retain];
        x->item = self;
        x->enabled = !*had;
        [all addObject:x];
        if (*had || count == 2) continue;
        *had = YES;
        id r = t->video ? [NSClassFromString(@"AVSampleBufferVideoRenderer") new] : [AVSampleBufferAudioRenderer new];
        feeds[count++] = (struct feed){t, r, 0, NAN};
        if (!t->video && pitch) [r setAudioTimePitchAlgorithm:pitch];
        if (t->video) {
            size = ((CGSize (*)(CMFormatDescriptionRef, Boolean, Boolean))SOWMediaSymbol(
                "CMVideoFormatDescriptionGetPresentationDimensions"))(t->format, true, true);
            CGRect turned = CGRectApplyAffineTransform((CGRect){CGPointZero, size}, t->turn);
            size = turned.size;
        }
    }
    double length = asset->movie->length;
    NSArray *seekable = [self seekable];
    if (asset->stream && asset->stream->start > 0)
        [clock setRate:0 time:CMTimeMakeWithSeconds(asset->stream->start, 1000000)];
    for (int i = 0; i < count; i++)
        [clock addRenderer:feeds[i].renderer];
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, work);
    __block SOWItem *me = self;
    dispatch_source_set_event_handler(timer, ^{
        @autoreleasepool {
            [me feed];
        }
    });
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 10, NSEC_PER_MSEC * 5);
    onMain(^{
        // WebKit passes a size on to the page only once it has taken in the film's description: in this very turn if
        // it made us for a known film, or soon after. First of all, since the page is told of the film at the same
        // time.
        if (!late) self.presentationSize = size;
        for (SOWItemTrack *x in all)
            if (!x->track->video) [x setEnabled:x->enabled];
        [player sowTuned];
        self.tracks = all;
        self.hasEnabledAudio = sound;
        self.hasEnabledVideo = picture;
        self.duration = [asset duration];
        self.seekableTimeRanges = seekable;
        self.canPlayFastForward = YES;
        self.status = 1;
        shape = size;
        [player->layer sowTake:self];
        if (late) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_MSEC), dispatch_get_main_queue(),
                           ^{ self.presentationSize = size; });
        }
        dispatch_async(work, ^{
            if (clock) {
                [asset->file->news release];
                asset->file->news = [^{ [me feed]; } copy];
            }
            dispatch_resume(timer);
        });
    });
}

// On the main thread
- (void)sowStop {
    id c = clock;
    clock = nil;
    player = nil;
    [self retain];
    dispatch_async(work, ^{
        @autoreleasepool {
            if (timer) dispatch_source_set_timer(timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
            [asset->file->news release];
            asset->file->news = nil;
            for (int i = 0; i < count; i++) {
                [feeds[i].renderer flush];
                [c removeRenderer:feeds[i].renderer atTime:kCMTimeZero completionHandler:nil];
            }
            [self endSeek:NO];
            [c release];
            onMain(^{ [self release]; });
        }
    });
}

// Of a live stream what its list offers, but for the last parts, as others leave them out too
- (NSArray *)seekable {
    double from = 0, to = asset->movie->length;
    if (asset->stream && asset->stream->live) {
        from = asset->stream->from;
        to = MAX(from, asset->stream->edge - 3 * asset->stream->target);
    }
    return isfinite(to)
               ? @[ [NSValue valueWithCMTimeRange:CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds(from, 90000),
                                                                            CMTimeMakeWithSeconds(to, 90000))] ]
               : @[];
}

static double shownAt(SOWMovieTrack *t, size_t i) {
    return (double)(t->samples[i].decode + t->samples[i].shift - t->start) / t->scale;
}

// Tells who asked for the jump under way that it is over
- (void)endSeek:(BOOL)arrived {
    if (!sought) return;
    void (^s)(BOOL) = sought;
    sought = nil;
    onMain(^{
        s(arrived);
        [s release];
    });
}

// Hands a renderer as many samples as it takes and as there are
- (void)fill:(struct feed *)f at:(double)now {
    SOWMovieTrack *t = f->t;
    while (f->next < t->count && [f->renderer isReadyForMoreMediaData]) {
        SOWSample *s = &t->samples[f->next];
        NSData *d = [asset read:s->at length:s->size];
        if (!d && asset->stream) {
            f->next++;
            continue;
        }
        if (!d) {
            if (s->at + s->size > asset->file->size)
                f->next = t->count;
            else
                [asset->file want:s->at];
            return;
        }
        CMSampleBufferRef b = SOWNewSample(t, s, d.bytes);
        double at = shownAt(t, f->next) + (double)s->duration / t->scale;
        // Between the key frame and the place of a seek: decoded only
        if (b && t->video && at < hidden) {
            CFArrayRef a = CMSampleBufferGetSampleAttachmentsArray(b, true);
            if (a && CFArrayGetCount(a))
                CFDictionarySetValue((void *)CFArrayGetValueAtIndex(a, 0), CFSTR("DoNotDisplay"), kCFBooleanTrue);
        }
        if (b) {
            [f->renderer enqueueSampleBuffer:b];
            CFRelease(b);
        }
        if (!(f->fed > at)) f->fed = at;
        f->next++;
        if (s->format != f->format) {
            f->format = s->format;
            if (t->video) [self grow:t to:s->format in:at - now];
        }
    }
}

// A stream forgets what is long past
- (void)trim:(double)now {
    SOWStream *stream = asset->stream;
    if (!stream) return;
    size_t gone[2];
    [stream keep:now];
    [stream cut:gone];
    for (int i = 0; i < count; i++)
        feeds[i].next -= MIN(feeds[i].next, gone[i]);
    asset->whole = stream->whole;
}

// A film in fragments gets its length once all of it is there
- (void)findEnd {
    if (!asset->whole || !isinf(asset->movie->length) || !asset->movie->fragmented) return;
    double end = 0;
    for (SOWMovieTrack *t in asset->movie->tracks)
        if (t->count) end = MAX(end, (double)(t->next - t->start) / t->scale);
    if (end <= 0) return;
    asset->movie->length = end;
    onMain(^{
        self.duration = [asset duration];
        self.seekableTimeRanges = @[ [NSValue valueWithCMTimeRange:CMTimeRangeMake(kCMTimeZero, duration)] ];
    });
}

// Keeps 8 MB ahead of what is needed next, and stops loading at 24 MB, so that a long film is not loaded whole.
- (void)loadFrom:(uint64_t)from {
    if (asset->stream) return;
    if (from != UINT64_MAX) {
        asset->file->limit = from + (24 << 20);
        if ([asset->file loadedFrom:from] < from + (8 << 20)) [asset->file want:from];
    } else if (!asset->whole) {
        asset->file->limit = UINT64_MAX;
    }
}

- (void)atEnd:(double)length {
    running = NO;
    ended = YES;
    wanted = 0;
    [clock setRate:0 time:CMTimeMakeWithSeconds(length, 1000000)];
    onMain(^{
        [player sowEnded];
        [[NSNotificationCenter defaultCenter] postNotificationName:AVPlayerItemDidPlayToEndTimeNotification
                                                            object:self];
    });
}

// After that many seconds, and then ten times a second again
- (void)feedIn:(double)wait {
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * 1e9)), NSEC_PER_SEC / 10,
                              NSEC_PER_MSEC);
}

- (void)feed {
    if (!clock || !count) return;
    double now = seeking ? target : self.now, least = INFINITY; // least: up to where all renderers have samples
    if (asset->file->failure) {
        NSError *e = asset->file->failure;
        onMain(^{
            if (self.status != 2) {
                self.error = e;
                self.status = 2;
            }
        });
    }
    [asset more:now + 8];
    [self trim:now];
    SOWStream *stream = asset->stream;
    uint64_t from = UINT64_MAX;
    BOOL all = YES;
    for (int i = 0; i < count; i++) {
        struct feed *f = &feeds[i];
        [self fill:f at:now];
        if (!asset->whole || f->next < f->t->count) {
            all = NO;
            least = MIN(least, isnan(f->fed) ? -1 : f->fed);
        }
        if (f->next < f->t->count) from = MIN(from, f->t->samples[f->next].at);
    }
    [self findEnd];
    [self loadFrom:from];
    double length = asset->movie->length;
    BOOL enough = all || least > now + (stream ? 1.5 : 0.4) ||
                  (least > now + 0.05 &&
                   (stream ? seconds(CMTimeRangeGetEnd([stream loaded])) > now + 2 : asset->file->size != UINT64_MAX) &&
                   [self full]),
         dry = !all && least < now + 0.03;
    if (seeking && (enough || least > now)) {
        seeking = NO;
        target = NAN;
        ended = NO;
        [self endSeek:YES];
    }
    if (seeking && [self busy]) [self feedIn:0.008]; // on the way there as fast as can be
    if (!seeking && wanted > 0 && !ended && !running && enough) {
        running = YES;
        [clock setRate:wanted];
        [self tell:2];
    } else if (running && dry) {
        running = NO;
        [clock setRate:0];
        [self tell:1];
        LOG("film: waits for data at %g", now);
    }
    if (running && isfinite(length) && now >= length - 0.002) [self atEnd:length];
    if (running && length - now < 0.15 * wanted) [self feedIn:MAX(length - now, 0.002) / wanted];
    if (playbackLikelyToKeepUp != enough || playbackBufferEmpty != dry) {
        onMain(^{
            if (playbackBufferEmpty != dry) self.playbackBufferEmpty = dry;
            if (playbackLikelyToKeepUp != enough) self.playbackLikelyToKeepUp = enough;
        });
    }
    // After a long pause
    if (stream && stream->live && dry && now < stream->from - 1 && !seeking) {
        LOG("film: %g left the live window", now);
        [self seekToTime:CMTimeMakeWithSeconds(MAX(stream->from, stream->edge - 3 * stream->target), 90000)];
    }
    if (!(beats++ % 5)) {
        [self ranges];
        if (stream) {
            NSArray *s = [self seekable];
            CMTime d = [asset duration];
            onMain(^{
                if (![s isEqual:seekableTimeRanges]) self.seekableTimeRanges = s;
                if (CMTimeCompare(d, duration)) self.duration = d;
            });
        }
    }
}

// The quality changes with the next pictures
- (void)grow:(SOWMovieTrack *)t to:(int)format in:(double)wait {
    if (format >= t->formats.count) return;
    CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions((CMFormatDescriptionRef)t->formats[format]);
    CGSize s = CGSizeMake(d.width, d.height);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(wait, 0) * NSEC_PER_SEC)), dispatch_get_main_queue(),
                   ^{
                       if (clock && !CGSizeEqualToSize(presentationSize, s)) self.presentationSize = s;
                   });
}

- (BOOL)busy {
    for (int i = 0; i < count; i++)
        if (feeds[i].t->video && feeds[i].next < feeds[i].t->count) return YES;
    return NO;
}

- (BOOL)full {
    for (int i = 0; i < count; i++)
        if (feeds[i].next < feeds[i].t->count && [feeds[i].renderer isReadyForMoreMediaData]) return NO;
    return YES;
}

- (void)tell:(long)s {
    onMain(^{
        if (player && player.timeControlStatus != s && player->asked > 0) player.timeControlStatus = s;
    });
}

// Which times are loaded, by the picture, or the sound if there is none
- (void)ranges {
    SOWMovieTrack *t = feeds[0].t;
    for (int i = 1; i < count; i++)
        if (feeds[i].t->video) t = feeds[i].t;
    NSMutableArray *a = [NSMutableArray array];
    double from = NAN, to = 0, length = asset->movie->length;
    uint64_t a0 = 0, b0 = 0;
    if (asset->stream) {
        CMTimeRange r = [asset->stream loaded];
        if (seconds(r.duration) > 0) [a addObject:[NSValue valueWithCMTimeRange:r]];
    } else if (asset->kind == MP3 || asset->kind == ADTS) {
        for (int i = 0; i < asset->file->count; i++) {
            double x = MAX(0, ((double)asset->file->spans[i].from - asset->soundFrom) / asset->rateOfBytes),
                   y = MIN(length, ((double)asset->file->spans[i].to - asset->soundFrom) / asset->rateOfBytes);
            if (y > x) {
                [a addObject:[NSValue valueWithCMTimeRange:CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds(x, 90000),
                                                                                     CMTimeMakeWithSeconds(y, 90000))]];
            }
        }
    } else {
        for (size_t i = 0; i <= t->count; i++) {
            BOOL here = NO;
            if (i < t->count) {
                SOWSample *s = &t->samples[i];
                if (s->at < a0 || s->at >= b0) {
                    a0 = s->at;
                    b0 = [asset->file loadedFrom:s->at];
                }
                here = s->at + s->size <= b0;
                if (here) {
                    double x = (double)(s->decode - t->start) / t->scale;
                    if (isnan(from)) from = i ? x : 0;
                    to = i + 1 == t->count && isfinite(length) && asset->whole ? length
                                                                               : x + (double)s->duration / t->scale;
                }
            }
            if (!here && !isnan(from)) {
                [a addObject:[NSValue valueWithCMTimeRange:CMTimeRangeFromTimeToTime(
                                                               CMTimeMakeWithSeconds(MAX(from, 0), 90000),
                                                               CMTimeMakeWithSeconds(to, 90000))]];
                from = NAN;
            }
        }
    }
    onMain(^{
        if (![a isEqual:loadedTimeRanges]) self.loadedTimeRanges = a;
    });
}

- (void)sowRate:(double)r {
    dispatch_async(work, ^{
        @autoreleasepool {
            wanted = r;
            if (r > 0) {
                if (ended && self.now < asset->movie->length - 0.01) ended = NO;
                if (running)
                    [clock setRate:r];
                else
                    [self feed];
            } else if (running) {
                running = NO;
                [clock setRate:0];
            }
        }
    });
}

- (void)seekToTime:(CMTime)t {
    [self seekToTime:t toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:nil];
}

- (void)seekToTime:(CMTime)t completionHandler:(void (^)(BOOL))done {
    [self seekToTime:t toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:done];
}

- (void)seekToTime:(CMTime)t toleranceBefore:(CMTime)b toleranceAfter:(CMTime)a completionHandler:(void (^)(BOOL))done {
    double to = MAX(0, seconds(t));
    if (isnan(to)) to = 0;
    done = [done copy];
    target = to;
    dispatch_async(work, ^{
        @autoreleasepool {
            [self endSeek:NO];
            if (!clock || !count) {
                target = NAN;
                onMain(^{
                    if (done) {
                        done(NO);
                        [done release];
                    }
                });
                return;
            }
            double length = asset->movie->length, x = isfinite(length) ? MIN(to, length) : to;
            sought = done;
            seeking = YES;
            ended = running = NO;
            target = x;
            hidden = isfinite(length) ? MIN(x, length - 0.5) : x;
            [clock setRate:0 time:CMTimeMakeWithSeconds(x, 1000000)];
            [asset jump:x];
            [asset more:x];
            // The picture first: it must begin at a key frame
            double start = x;
            for (int k = 0; k < 2; k++) {
                for (int i = 0; i < count; i++) {
                    struct feed *f = &feeds[i];
                    SOWMovieTrack *m = f->t;
                    if (m->video != !k) continue;
                    [f->renderer flush];
                    f->fed = NAN;
                    size_t lo = 0, hi = m->count;
                    int64_t want = (int64_t)(start * m->scale) + m->start;
                    while (lo < hi) {
                        size_t mid = (lo + hi) / 2;
                        if (m->samples[mid].decode <= want)
                            lo = mid + 1;
                        else
                            hi = mid;
                    }
                    if (lo) lo--;
                    while (lo && !m->samples[lo].key)
                        lo--;
                    f->next = lo;
                }
            }
            [self feed];
        }
    });
}

- (void)cancelPendingSeeks {
    dispatch_async(work, ^{ [self endSeek:NO]; });
}

ALSO(@"AVPlayerItem");
MISSING("item");

@end
