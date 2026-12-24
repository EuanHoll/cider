// AVPlayer and AVPlayerLayer, and AVPlayerItemVideoOutput: a film's pictures for pages that draw them.
#import "films.h"

@implementation SOWPlayer
@synthesize status, timeControlStatus, error, allowsExternalPlayback, externalPlaybackActive,
    outputObscuredDueToInsufficientExternalProtection, automaticallyWaitsToMinimizeStalling,
    appliesMediaSelectionCriteriaAutomatically, audioOutputDeviceUniqueID, actionAtItemEnd;

- (id)init {
    if ((self = [super init])) {
        clock = [AVSampleBufferRenderSynchronizer new];
        loud = 1;
        status = 1;
        automaticallyWaitsToMinimizeStalling = YES;
    }
    return self;
}

- (id)initWithPlayerItem:(id)i {
    if ((self = [self init])) [self replaceCurrentItemWithPlayerItem:i];
    return self;
}

- (id)initWithURL:(NSURL *)u {
    return [self initWithPlayerItem:[[[SOWItem alloc] initWithURL:u] autorelease]];
}

- (void)dealloc {
    [item sowStop];
    [item release];
    item = nil;
    [clock setRate:0];
    [clock release];
    clock = nil;
    [error release];
    [audioOutputDeviceUniqueID release];
    [super dealloc];
}

- (void)replaceCurrentItemWithPlayerItem:(SOWItem *)i {
    if (i == item) return;
    [self willChangeValueForKey:@"currentItem"];
    [item sowStop];
    [item autorelease];
    item = [i retain];
    [clock setRate:0 time:kCMTimeZero];
    [i sowStart:self];
    if (asked) [i sowRate:asked];
    [self didChangeValueForKey:@"currentItem"];
}

- (id)currentItem {
    return item;
}

- (CMTime)currentTime {
    return item ? [item currentTime] : kCMTimeZero;
}

- (float)rate {
    return asked;
}

- (void)setRate:(float)r {
    r = MAX(r, 0);
    BOOL new = r != asked;
    if (new) [self willChangeValueForKey:@"rate"];
    asked = r;
    if (new) [self didChangeValueForKey:@"rate"];
    long s = !r ? 0 : item && item->running ? 2 : 1;
    if (timeControlStatus != s) self.timeControlStatus = s;
    [item sowRate:r];
}

- (void)setRate:(float)r time:(CMTime)t atHostTime:(CMTime)h {
    [self setRate:r];
}

- (void)play {
    [self setRate:1];
}

- (void)pause {
    [self setRate:0];
}

- (void)sowEnded {
    [self willChangeValueForKey:@"rate"];
    asked = 0;
    [self didChangeValueForKey:@"rate"];
    self.timeControlStatus = 0;
}

- (void)sowTuned {
    for (int i = 0; item && i < item->count; i++) {
        if (!item->feeds[i].t->video) {
            [item->feeds[i].renderer setVolume:loud];
            BOOL on = YES;
            for (SOWItemTrack *t in item.tracks)
                if (t->track == item->feeds[i].t) on = t->enabled;
            [item->feeds[i].renderer setMuted:quiet || !on];
        }
    }
}

- (float)volume {
    return loud;
}

- (void)setVolume:(float)v {
    loud = v;
    [self sowTuned];
}

- (BOOL)isMuted {
    return quiet;
}

- (void)setMuted:(BOOL)m {
    quiet = m;
    [self sowTuned];
}

- (void)_setSuppressesAudioRendering:(BOOL)s {
}

- (void)setVideoRangeOverride:(id)o {
}

- (void)setDisconnectedFromSystemAudio:(BOOL)d completionHandler:(void (^)(BOOL))done {
    if (done) {
        done = [[done copy] autorelease];
        onMain(^{ done(YES); });
    }
}

- (void)seekToTime:(CMTime)t {
    [item seekToTime:t];
}

- (void)seekToTime:(CMTime)t toleranceBefore:(CMTime)b toleranceAfter:(CMTime)a completionHandler:(void (^)(BOOL))d {
    [item seekToTime:t toleranceBefore:b toleranceAfter:a completionHandler:d];
}

- (void)setOutputContext:(id)c {
}

- (void)setClosedCaptionDisplayEnabled:(BOOL)e {
}

- (long)externalPlaybackType {
    return 0;
}

- (id)reasonForWaitingToPlay {
    return nil;
}

- (BOOL)preventsDisplaySleepDuringVideoPlayback {
    return NO;
}

- (void)setPreventsDisplaySleepDuringVideoPlayback:(BOOL)p {
}

- (id)addPeriodicTimeObserverForInterval:(CMTime)i queue:(dispatch_queue_t)q usingBlock:(void (^)(CMTime))b {
    return [clock addPeriodicTimeObserverForInterval:i queue:q usingBlock:b];
}

- (id)addBoundaryTimeObserverForTimes:(NSArray *)t queue:(dispatch_queue_t)q usingBlock:(void (^)(void))b {
    return [clock addBoundaryTimeObserverForTimes:t queue:q usingBlock:b];
}

- (void)removeTimeObserver:(id)o {
    [clock removeTimeObserver:o];
}

ALSO(@"AVPlayer");
MISSING("player");

@end

@implementation SOWPlayerLayer

+ (id)playerLayerWithPlayer:(id)p {
    SOWPlayerLayer *l = [[self new] autorelease];
    [l setPlayer:p];
    return l;
}

- (id)init {
    if ((self = [super init])) {
        picture = [CALayer new];
        picture.contentsGravity = kCAGravityResize;
        [self addSublayer:picture];
        gravity = [AVLayerVideoGravityResizeAspect copy];
        self.masksToBounds = YES;
        turn = CGAffineTransformIdentity;
    }
    return self;
}

- (void)dealloc {
    if (player) [self setPlayer:nil];
    [picture release];
    [gravity release];
    [super dealloc];
}

- (id)player {
    return player;
}

- (void)setPlayer:(SOWPlayer *)p {
    if (p == player) return;
    if (player) {
        if (player->layer == self) player->layer = nil;
        if (player->item) [player->item sowSurface:nil owner:nil];
        [player release];
    }
    player = [p retain];
    if (p) {
        p->layer = self;
        if (p->item) [self sowTake:p->item];
    }
}

- (void)sowTake:(SOWItem *)i {
    for (int k = 0; k < i->count; k++) {
        if (i->feeds[k].t->video) {
            turn = i->feeds[k].t->turn;
            shape = i->shape;
            [self setNeedsLayout];
            [self layoutIfNeeded];
            [i sowSurface:picture owner:self];
        }
    }
}

- (BOOL)isReadyForDisplay {
    return ready;
}

- (void)sowDidShow {
    if (ready) return;
    [self willChangeValueForKey:@"readyForDisplay"];
    ready = YES;
    [self didChangeValueForKey:@"readyForDisplay"];
}

- (NSString *)videoGravity {
    return gravity;
}

- (void)setVideoGravity:(NSString *)g {
    [gravity autorelease];
    gravity = [g copy];
    [self setNeedsLayout];
}

- (void)setBounds:(CGRect)b {
    [super setBounds:b];
    [self place];
}

- (void)setFrame:(CGRect)f {
    [super setFrame:f];
    [self place];
}

- (void)layoutSublayers {
    [super layoutSublayers];
    [self place];
}

// The picture fills the layer or fits in it, turned as the film says (phones film sideways), whose y runs down while
// a layer's runs up
- (void)place {
    CGSize b = self.bounds.size;
    double w = shape.width, h = shape.height;
    if (!w || !h || !b.width || !b.height) return;
    BOOL stretch = [gravity isEqual:AVLayerVideoGravityResize],
         fill = [gravity isEqual:AVLayerVideoGravityResizeAspectFill];
    double x = b.width / w, y = b.height / h, k = fill ? MAX(x, y) : MIN(x, y);
    if (!stretch) x = y = k;
    w *= x;
    h *= y;
    BOOL side = fabs(turn.b) > fabs(turn.a);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    picture.bounds = side ? CGRectMake(0, 0, h, w) : CGRectMake(0, 0, w, h);
    picture.position = CGPointMake(b.width / 2, b.height / 2);
    picture.affineTransform = CGAffineTransformMake(turn.a, -turn.b, -turn.c, turn.d, 0, 0);
    [CATransaction commit];
}

- (CGRect)videoRect {
    return picture.frame;
}

- (id)videoPerformanceMetrics {
    for (int i = 0; player && player->item && i < player->item->count; i++)
        if (player->item->feeds[i].t->video) return [player->item->feeds[i].renderer videoPerformanceMetrics];
    return nil;
}

ALSO(@"AVPlayerLayer");

@end

@implementation SOWItem (Surface)

- (void)sowSurface:(CALayer *)l owner:(SOWPlayerLayer *)o {
    for (int i = 0; i < count; i++)
        if (feeds[i].t->video) [feeds[i].renderer sowSetLayer:l owner:o];
}

@end

@implementation SOWVideoOutput

- (id)initWithPixelBufferAttributes:(NSDictionary *)a {
    return [super init];
}

- (id)initWithOutputSettings:(NSDictionary *)a {
    return [super init];
}

- (void)dealloc {
    CVPixelBufferRelease(last);
    if (queue) dispatch_release(queue);
    [super dealloc];
}

- (void)sowSetItem:(SOWItem *)i {
    @synchronized(self) {
        item = i;
    }
}

- (void)setDelegate:(id)d queue:(dispatch_queue_t)q {
    @synchronized(self) {
        delegate = d;
        if (q) dispatch_retain(q);
        if (queue) dispatch_release(queue);
        queue = q;
    }
}

- (id)delegate {
    return delegate;
}

- (dispatch_queue_t)delegateQueue {
    return queue;
}

- (CVPixelBufferRef)fresh {
    @synchronized(self) {
        CVPixelBufferRef p = [item sowShown];
        return p != last ? p : NULL;
    }
}

- (void)requestNotificationOfMediaDataChangeAsSoonAsPossible {
    @synchronized(self) {
        if (waiting) return;
        waiting = YES;
    }
    [self look];
}

// For a new frame, until there is one
- (void)look {
    @synchronized(self) {
        if (!queue || !delegate || !item) {
            waiting = NO;
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC), queue, ^{
            @autoreleasepool {
                if (!self.fresh) {
                    [self look];
                    return;
                }
                id d;
                @synchronized(self) {
                    waiting = NO;
                    d = [[delegate retain] autorelease];
                }
                if ([d respondsToSelector:@selector(outputMediaDataWillChange:)])
                    [d outputMediaDataWillChange:(id)self];
            }
        });
    }
}

- (void)requestNotificationOfMediaDataChangeWithAdvanceInterval:(double)i {
    [self requestNotificationOfMediaDataChangeAsSoonAsPossible];
}

- (CMTime)earliestAvailablePixelBufferItemTime {
    return self.fresh ? [item currentTime] : kCMTimeInvalid;
}

- (BOOL)hasNewPixelBufferForItemTime:(CMTime)t {
    return self.fresh != NULL;
}

- (CVPixelBufferRef)copyPixelBufferForItemTime:(CMTime)t itemTimeForDisplay:(CMTime *)d {
    if (d) *d = t;
    @synchronized(self) {
        CVPixelBufferRef p = self.fresh;
        if (!p) return NULL;
        CVPixelBufferRelease(last);
        last = CVPixelBufferRetain(p);
        return CVPixelBufferRetain(p);
    }
}

- (CMTime)itemTimeForHostTime:(double)h {
    return [item currentTime];
}

- (CMTime)itemTimeForMachAbsoluteTime:(int64_t)h {
    return [item currentTime];
}

- (void)setSuppressesPlayerRendering:(BOOL)s {
}

ALSO(@"AVPlayerItemVideoOutput");
MISSING("video output");

@end
