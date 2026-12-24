// AVSampleBufferAudioRenderer: decodes the sound of a film and plays it by the clock.
#import "renderers.h"

#define RATE 48000

NOTE(AVSampleBufferAudioRendererWasFlushedAutomaticallyNotification)

// A piece of decoded sound, in stereo
struct sound {
    struct sound *next;
    double time;
    long frames;
    int generation;
    float s[];
};

@implementation SOWAudioRenderer
@synthesize error = myError, audioTimePitchAlgorithm = pitch, audioOutputDeviceUniqueID = device, status = myStatus;

- (instancetype)init {
    if (!(self = [super init])) return nil;
    pthread_mutex_init(&lock, NULL);
    queue = dispatch_queue_create("sow.sound", NULL);
    waiting = [NSMutableArray new];
    loud = 1;
    expected = NAN;
    playhead = NAN;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    __block SOWAudioRenderer *me = self;
    dispatch_source_set_event_handler(timer, ^{ [me step]; });
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 50000000, 5000000);
    dispatch_resume(timer);
    return self;
}

- (void)dealloc {
    dispatch_source_cancel(timer);
    if (dispatch_get_current_queue() != queue) dispatch_sync(queue, ^{});
    [self stopUnit];
    dispatch_release(timer);
    dispatch_release(queue);
    [self drop];
    if (converter) AudioConverterDispose(converter);
    if (format) CFRelease(format);
    if (base) CFRelease(base);
    [ask release];
    if (asker) dispatch_release(asker);
    [waiting release];
    [myError release];
    [pitch release];
    [device release];
    [film release];
    pthread_mutex_destroy(&lock);
    queue = NULL;
    [super dealloc];
}

// What was there before a flush goes when the new sound of its time comes; what is earlier stays until it has been
// heard.
- (void)dropFrom:(double)t {
    struct sound **p = &first;
    last = NULL;
    while (*p) {
        struct sound *n = *p;
        if (n->time + n->frames / (double)RATE > t) {
            *p = n->next;
            free(n);
        } else {
            last = n;
            p = &n->next;
        }
    }
}

- (void)drop {
    while (first) {
        struct sound *n = first->next;
        free(first);
        first = n;
    }
    last = NULL;
}

- (void)stopUnit {
    if (unit) {
        AudioOutputUnitStop(unit);
        AudioUnitUninitialize(unit);
        AudioComponentInstanceDispose(unit);
        unit = NULL;
    }
    running = NO;
}

- (void)wake {
    dispatch_async(queue, ^{ [self step]; });
}

- (void)sowSetTimebase:(CMTimebaseRef)b {
    pthread_mutex_lock(&lock);
    if (b) CFRetain(b);
    if (base) CFRelease(base);
    base = b;
    pthread_mutex_unlock(&lock);
    [self wake];
}

- (void)sowClockChanged {
    [self wake];
}

- (CMTimebaseRef)timebase {
    return base;
}

- (void)sowSetFilm:(SOWFilm *)f {
    pthread_mutex_lock(&lock);
    [film autorelease];
    film = [f retain];
    pthread_mutex_unlock(&lock);
}

- (void)sowFilmHasRoom {
    [self wake];
}

- (void)sowFilmFailed:(int32_t)code {
    self.status = 2;
    self.error = [NSError errorWithDomain:AVFoundationErrorDomain code:-11821 userInfo:nil];
}

- (void)sowFilmShows:(id)surface {
}

// Only while it plays protected samples
- (SOWFilm *)film {
    pthread_mutex_lock(&lock);
    SOWFilm *f = away ? [[film retain] autorelease] : nil;
    pthread_mutex_unlock(&lock);
    return f;
}

- (float)volume {
    return loud;
}

- (void)setVolume:(float)v {
    loud = v;
    [self.film setLoud:quiet ? 0 : loud];
}

- (BOOL)isMuted {
    return quiet;
}

- (void)setMuted:(BOOL)m {
    quiet = m;
    [self.film setLoud:quiet ? 0 : loud];
}

- (void)enqueueSampleBuffer:(CMSampleBufferRef)s {
    if (!s) return;
    pthread_mutex_lock(&lock);
    BOOL protected = SOWProtection(s) != NULL, first = protected && !away;
    if (protected && film) away = YES;
    SOWFilm *f = protected ? [[film retain] autorelease] : nil;
    if (!protected) [waiting addObject:(id)s];
    pthread_mutex_unlock(&lock);
    if (first) [f setLoud:quiet ? 0 : loud];
    if (protected)
        [f take:s track:1 from:self];
    else
        [self wake];
}

static OSStatus feed(AudioConverterRef c, UInt32 *n, AudioBufferList *out, AudioStreamPacketDescription **d,
                     void *info) {
    // "no more for now"
    SOWAudioRenderer *me = info;
    long left = me->inputPackets - me->given;
    if (left <= 0) {
        *n = 0;
        return 1;
    }
    if (me->packets) {
        const AudioStreamPacketDescription *p = me->packets + me->given;
        out->mBuffers[0].mData = (void *)(me->input + p->mStartOffset);
        out->mBuffers[0].mDataByteSize = p->mDataByteSize;
        me->one = (AudioStreamPacketDescription){0, p->mVariableFramesInPacket, p->mDataByteSize};
        if (d) *d = &me->one;
        *n = 1;
        me->given++;
    } else {
        long k = MIN(left, *n);
        out->mBuffers[0].mData = (void *)(me->input + me->given * me->packetSize);
        out->mBuffers[0].mDataByteSize = k * me->packetSize;
        *n = k;
        me->given += k;
    }
    return 0;
}

- (void)decode:(CMSampleBufferRef)s {
    CMFormatDescriptionRef f = CMSampleBufferGetFormatDescription(s);
    const AudioStreamBasicDescription *in = CMAudioFormatDescriptionGetStreamBasicDescription(f);
    CMBlockBufferRef b = CMSampleBufferGetDataBuffer(s);
    char *bytes;
    size_t size;
    if (!in || !b || CMBlockBufferGetDataPointer(b, 0, NULL, &size, &bytes)) {
        static BOOL told;
        if (!told) {
            told = YES;
            LOG("sound without data: format %d, buffer %d", in != NULL, b != NULL);
        }
        return;
    }
    if (!converter || !format || !CMFormatDescriptionEqual(format, f)) {
        if (converter) AudioConverterDispose(converter);
        converter = NULL;
        if (format) CFRelease(format);
        format = (void *)CFRetain(f);
        AudioStreamBasicDescription out = {RATE, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked, 8, 1, 8, 2,
                                           32};
        OSStatus e = AudioConverterNew(in, &out, &converter);
        size_t n = 0;
        const void *cookie = CMAudioFormatDescriptionGetMagicCookie(f, &n);
        if (!e && n) AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, n, cookie);
        LOG("sound decoder for %.4s, %g Hz, %u channels, cookie of %zu bytes: %d",
            (char *)&(FourCharCode){CFSwapInt32(in->mFormatID)}, in->mSampleRate, (unsigned)in->mChannelsPerFrame, n,
            (int)e);
        if (e) {
            converter = NULL;
            self.status = 2;
            self.error = [NSError errorWithDomain:AVFoundationErrorDomain code:-11821 userInfo:nil];
            return;
        }
    }
    double t = seconds(SOWTimeOf(s));
    if (isnan(expected) || fabs(t - expected) > 0.1) {
        if (!isnan(expected)) AudioConverterReset(converter);
        expected = t;
    }
    CMItemCount n;
    packets = SOWPackets(s, &n);
    input = (void *)bytes;
    inputSize = size;
    given = 0;
    packetSize = in->mBytesPerPacket ?: in->mBytesPerFrame ?: 1;
    inputPackets = packets ? n : in->mFormatID == kAudioFormatLinearPCM ? size / packetSize : 0;
    if (!packets && !inputPackets) { // one packet after the other, told apart by the sample sizes
        n = CMSampleBufferGetNumSamples(s);
        AudioStreamPacketDescription *p = calloc(n, sizeof *p);
        size_t at = 0;
        size_t (*sizeAt)(CMSampleBufferRef, CMItemIndex) = SOWMediaSymbol("CMSampleBufferGetSampleSize");
        for (CMItemCount i = 0; i < n; i++) {
            p[i].mStartOffset = at;
            p[i].mDataByteSize = sizeAt(s, i);
            at += p[i].mDataByteSize;
        }
        if (at <= size) {
            packets = p;
            inputPackets = n;
            [NSData dataWithBytesNoCopy:p length:n * sizeof *p freeWhenDone:YES];
        } else {
            free(p);
        }
    }
    while (converter) {
        UInt32 want = 4096;
        struct sound *c = malloc(sizeof *c + want * 8);
        AudioBufferList list = {1, {{2, want * 8, c->s}}};
        OSStatus e = AudioConverterFillComplexBuffer(converter, feed, self, &want, &list, NULL);
        if (!want) {
            free(c);
            break;
        }
        c = realloc(c, sizeof *c + want * 8);
        c->next = NULL;
        c->time = expected;
        c->frames = want;
        c->generation = seen;
        expected += want / (double)RATE;
        pthread_mutex_lock(&lock);
        if (first && last->generation != c->generation) [self dropFrom:c->time];
        if (last)
            last->next = c;
        else
            first = c;
        last = c;
        pthread_mutex_unlock(&lock);
        if (e) break;
    }
}

- (double)ahead {
    pthread_mutex_lock(&lock);
    double now = base ? seconds(CMTimebaseGetTime(base)) : 0,
           end = last ? last->time + last->frames / (double)RATE : now;
    pthread_mutex_unlock(&lock);
    return isnan(now) ? 0 : end - now;
}

- (BOOL)isReadyForMoreMediaData {
    SOWFilm *f = self.film;
    if (f) return [f roomFor:1];
    double a = self.ahead;
    pthread_mutex_lock(&lock);
    BOOL r = waiting.count < 100 && a < 3;
    pthread_mutex_unlock(&lock);
    return r;
}

- (BOOL)hasSufficientMediaDataForReliablePlaybackStart {
    return self.ahead > 0.1 || [self.film holds:1];
}

// Pulls the sound for the clock's time, so that it stays with the picture; at another rate it is read faster or
// slower.
static OSStatus play(void *info, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *stamp, UInt32 bus,
                     UInt32 frames, AudioBufferList *out) {
    SOWAudioRenderer *me = info;
    float *to = out->mBuffers[0].mData;
    memset(to, 0, out->mBuffers[0].mDataByteSize);
    pthread_mutex_lock(&me->lock);
    double rate = me->base ? CMTimebaseGetRate(me->base) : 0,
           now = me->base ? seconds(CMTimebaseGetTime(me->base)) : NAN;
    float gain = me->quiet ? 0 : me->loud;
    // When it will be heard
    uint64_t host = mach_absolute_time();
    if (stamp && stamp->mFlags & kAudioTimeStampHostTimeValid && stamp->mHostTime > host)
        now += rate * MIN(0.5, AudioConvertHostTimeToNanos(stamp->mHostTime - host) / 1e9);
    if (rate > 0 && !isnan(now)) {
        if (isnan(me->playhead) || fabs(me->playhead - now) > 0.1) me->playhead = now;
        struct sound *c = me->first;
        for (UInt32 i = 0; i < frames; i++, me->playhead += rate / RATE) {
            while (c && me->playhead >= c->time + c->frames / (double)RATE)
                c = c->next;
            if (!c) break;
            double at = (me->playhead - c->time) * RATE;
            if (at < 0) continue;
            long k = at;
            float x = at - k;
            const float *a = c->s + k * 2, *b = k + 1 < c->frames ? a + 2 : a;
            to[i * 2] = gain * (a[0] + (b[0] - a[0]) * x);
            to[i * 2 + 1] = gain * (a[1] + (b[1] - a[1]) * x);
        }
    } else {
        me->playhead = NAN;
    }
    pthread_mutex_unlock(&me->lock);
    return 0;
}

- (void)startUnit {
    AudioComponentDescription d = {kAudioUnitType_Output, kAudioUnitSubType_DefaultOutput, kAudioUnitManufacturer_Apple,
                                   0, 0};
    AudioComponent c = AudioComponentFindNext(NULL, &d);
    OSStatus e = c ? AudioComponentInstanceNew(c, &unit) : -1;
    AudioStreamBasicDescription f = {RATE, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked, 8, 1, 8, 2, 32};
    AURenderCallbackStruct r = {play, self};
    if (!e) e = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f);
    if (!e)
        e = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &r, sizeof r);
    if (!e) e = AudioUnitInitialize(unit);
    SOWSoundBuffer(2048);
    if (!e) e = AudioOutputUnitStart(unit);
    LOG("sound output: %d", (int)e);
    if (e) {
        if (unit) AudioComponentInstanceDispose(unit);
        unit = NULL;
        noDevice = YES;
    } else {
        running = YES;
    }
}

- (void)step {
    @autoreleasepool {
        pthread_mutex_lock(&lock);
        int g = generation;
        pthread_mutex_unlock(&lock);
        if (g != seen) {
            seen = g;
            expected = NAN;
            if (converter) AudioConverterReset(converter);
        }
        while (self.ahead < 2) {
            pthread_mutex_lock(&lock);
            id s = g == generation ? [[waiting firstObject] retain] : nil;
            if (s) [waiting removeObjectAtIndex:0];
            pthread_mutex_unlock(&lock);
            if (!s) break;
            [self decode:(CMSampleBufferRef)s];
            [s release];
        }
        pthread_mutex_lock(&lock);
        double rate = base ? CMTimebaseGetRate(base) : 0, now = base ? seconds(CMTimebaseGetTime(base)) : NAN;
        while (first && !isnan(now) && first->time + first->frames / (double)RATE < now - 0.5) {
            struct sound *n = first->next;
            free(first);
            first = n;
            if (!n) last = NULL;
        }
        void (^more)(void) = ask && waiting.count < 100 && (!away || [film roomFor:1]) ? [ask retain] : nil;
        dispatch_queue_t on = asker;
        if (more) dispatch_retain(on);
        BOOL sound = first != NULL;
        pthread_mutex_unlock(&lock);
        if (rate > 0 && sound && !unit && !noDevice)
            [self startUnit];
        else if (rate <= 0 && unit)
            [self stopUnit];
        if (more) {
            if (self.ahead < 3) {
                dispatch_async(on, ^{
                    pthread_mutex_lock(&lock);
                    BOOL go = ask == more;
                    pthread_mutex_unlock(&lock);
                    if (go) more();
                });
            }
            [more release];
            dispatch_release(on);
        }
    }
}

// While the film plays, a page puts better sound in the place of what is there: YouTube does it soon after the start.
// WebKit empties us, stops the clock and has the new sound sent by the page's process, which is busy with the page's
// scripts then, for up to a second. So the old sound plays on until the new one is there, and the clock runs on
// (SOWSynchronizer).
- (void)flush {
    [self.film flush:1];
    pthread_mutex_lock(&lock);
    BOOL on = base && CMTimebaseGetRate(base) > 0 && !away;
    away = NO;
    [waiting removeAllObjects];
    if (!on) {
        [self drop];
        playhead = NAN;
    }
    generation++;
    pthread_mutex_unlock(&lock);
    [self wake];
}

- (BOOL)sowPlaysOn {
    return self.ahead > 0.1 && !self.film;
}

- (void)flushFromSourceTime:(CMTime)t completionHandler:(void (^)(BOOL))done {
    [self flush];
    if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(YES); });
}

- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)q usingBlock:(void (^)(void))block {
    pthread_mutex_lock(&lock);
    id old = ask;
    dispatch_queue_t oldQueue = asker;
    ask = [block copy];
    dispatch_retain(asker = q);
    pthread_mutex_unlock(&lock);
    [old release];
    if (oldQueue) dispatch_release(oldQueue);
    [self wake];
}

- (void)stopRequestingMediaData {
    if (!queue) return;
    pthread_mutex_lock(&lock);
    id old = ask;
    ask = nil;
    pthread_mutex_unlock(&lock);
    [old autorelease];
}

@end
