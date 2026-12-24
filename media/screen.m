// ScreenCaptureKit, as far as WebKit uses it to share a window or a screen (getDisplayMedia): the list to pick from
// and the pictures are Windows' own (native/src/screen.cpp). Safari has asked by then whether the site may; this runs
// in the GPU process. Darling's classes know no list and look at a Linux screen; WebKit's calls lead to these
// instead.
#import "media.h"
#include "../native/media/media.h"
#include "pictures.h"
#include <objc/message.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <stdatomic.h>
extern uint64_t SOWMediaCall(uint32_t what, uint64_t argument);
extern id objc_initWeak(id *, id), objc_loadWeakRetained(id *), objc_storeWeak(id *, id);
extern void objc_destroyWeak(id *);

// SCShareableContentStyle
enum { ANY, WINDOW, DISPLAY };

// What the user has picked: Apple's window, display and filter in one
@interface SOWShown : NSObject {
@public
    struct capture_pick what;
}
@end

@implementation SOWShown

- (uint32_t)windowID {
    return what.number;
}

- (uint32_t)displayID {
    return what.number;
}

- (NSString *)title {
    return @(what.name) ?: @"";
}

- (BOOL)isOnScreen {
    return YES;
}

- (id)owningApplication {
    return nil;
}

- (CGRect)frame {
    return CGRectMake(0, 0, what.width, what.height);
}

- (NSInteger)width {
    return what.width;
}

- (NSInteger)height {
    return what.height;
}

- (NSInteger)style {
    return what.kind == CAPTURE_WINDOW ? WINDOW : DISPLAY;
}

- (NSArray *)includedWindows {
    return what.kind == CAPTURE_WINDOW ? @[ self ] : @[];
}

- (NSArray *)includedDisplays {
    return what.kind == CAPTURE_SCREEN ? @[ self ] : @[];
}

- (NSArray *)includedApplications {
    return @[];
}

- (CGRect)contentRect {
    return self.frame;
}

- (float)pointPixelScale {
    return 1;
}

- (BOOL)includeMenuBar {
    return NO;
}

- (id)copyWithZone:(NSZone *)z {
    return [self retain];
}

@end

@interface SOWPicker : NSObject {
    NSMutableArray *observers;
    BOOL active;
    uint32_t turn;
}
@property (retain) id defaultConfiguration, maximumStreamCount;
@end

@implementation SOWPicker

+ (id)sharedPicker {
    static id one;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ one = [self new]; });
    return one;
}

- (id)init {
    if ((self = [super init])) observers = [NSMutableArray new];
    return self;
}

- (void)addObserver:(id)o {
    if (o && [observers indexOfObjectIdenticalTo:o] == NSNotFound) [observers addObject:o];
}

- (void)removeObserver:(id)o {
    [observers removeObjectIdenticalTo:o];
}

- (BOOL)isActive {
    return active;
}

// WebKit has waited for a minute, or the page has gone
- (void)setActive:(BOOL)on {
    active = on;
    if (!on) {
        turn++;
        SOWMediaCall(CAPTURE_UNPICK, 0);
    }
}

- (void)setConfiguration:(id)c forStream:(id)s {
}

- (void)presentPickerForStream:(id)stream usingContentStyle:(NSInteger)style {
    uint32_t mine = ++turn;
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        SOWShown *s = [SOWShown new];
        s->what.want = style == WINDOW ? CAPTURE_WINDOW : style == DISPLAY ? CAPTURE_SCREEN : 0;
        BOOL yes = SOWMediaCall(CAPTURE_PICK, (uint64_t)&s->what) == 1;
        LOG("shared: %s %dx%d", yes ? s->what.kind == CAPTURE_WINDOW ? "a window" : "a screen" : "nothing",
            s->what.width, s->what.height);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (mine == turn) {
                for (id o in [[observers copy] autorelease]) {
                    if (yes) {
                        ((void (*)(id, SEL, id, id, id))objc_msgSend)(
                            o, sel_getUid("contentSharingPicker:didUpdateWithFilter:forStream:"), self, s, stream);
                    } else {
                        ((void (*)(id, SEL, id, id))objc_msgSend)(
                            o, sel_getUid("contentSharingPicker:didCancelForStream:"), self, stream);
                    }
                }
            }
            [s release];
        });
    });
}

- (void)present {
    [self presentPickerForStream:nil usingContentStyle:ANY];
}

- (void)presentPickerUsingContentStyle:(NSInteger)s {
    [self presentPickerForStream:nil usingContentStyle:s];
}

- (void)presentPickerForStream:(id)s {
    [self presentPickerForStream:s usingContentStyle:ANY];
}

@end

@interface NSObject (SOWConfiguration)
- (OSType)pixelFormat;
- (CMTime)minimumFrameInterval;
@end

@interface SOWScreen : NSObject {
    SOWShown *shown;
    id configuration, delegate, output;
    dispatch_queue_t queue, work;
    pthread_t thread;
    uint64_t stream;
    atomic_bool over;
    atomic_int waiting;
    struct sow_pictures pool;
}
@end

@implementation SOWScreen

- (id)initWithFilter:(SOWShown *)f configuration:(id)c delegate:(id)d {
    if (!(self = [super init])) return nil;
    if (![f isKindOfClass:[SOWShown class]]) {
        [self release];
        return nil;
    }
    shown = [f retain];
    configuration = [c retain];
    objc_initWeak(&delegate, d);
    objc_initWeak(&output, nil);
    work = dispatch_queue_create("screen", NULL);
    return self;
}

- (BOOL)addStreamOutput:(id)o type:(NSInteger)type sampleHandlerQueue:(dispatch_queue_t)q error:(NSError **)e {
    if (type) return NO;
    @synchronized(self) {
        objc_storeWeak(&output, o);
        if (q) dispatch_retain(q);
        if (queue) dispatch_release(queue);
        queue = q;
    }
    return YES;
}

- (BOOL)removeStreamOutput:(id)o type:(NSInteger)type error:(NSError **)e {
    @synchronized(self) {
        objc_storeWeak(&output, nil);
    }
    return YES;
}

- (void)give:(const struct capture_read *)r {
    static NSString *names[4];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *n[] = {"SCStreamFrameInfoStatus", "SCStreamFrameInfoScaleFactor", "SCStreamFrameInfoContentScale",
                           "SCStreamFrameInfoContentRect"};
        for (int i = 0; i < 4; i++) {
            NSString **s = dlsym(RTLD_DEFAULT, n[i]);
            names[i] = s ? *s : @(n[i]);
        }
    });
    if (atomic_load(&waiting) >= 2) return;
    id to;
    dispatch_queue_t q;
    OSType kind;
    @synchronized(self) {
        to = objc_loadWeakRetained(&output);
        q = queue;
        kind = [configuration pixelFormat];
    }
    if (!to || !q) {
        [to release];
        return;
    }
    // Always all of it: WebKit asks for another size when the window has one
    CMSampleBufferRef s =
        SOWPicture(&pool, r, r->width, r->height, kind, CMClockMakeHostTimeFromSystemUnits(mach_absolute_time()));
    if (!s) {
        [to release];
        return;
    }
    CFArrayRef all = CMSampleBufferGetSampleAttachmentsArray(s, true);
    CFDictionaryRef rect = CGRectCreateDictionaryRepresentation(CGRectMake(0, 0, r->width, r->height));
    // The status 0 says that the picture is complete
    if (all && CFArrayGetCount(all)) {
        NSMutableDictionary *d = (id)CFArrayGetValueAtIndex(all, 0);
        d[names[0]] = @0;
        d[names[1]] = @1;
        d[names[2]] = @1;
        d[names[3]] = (id)rect;
    }
    CFRelease(rect);
    atomic_fetch_add(&waiting, 1);
    [self retain];
    dispatch_async(q, ^{
        @autoreleasepool {
            ((void (*)(id, SEL, id, CMSampleBufferRef, NSInteger))objc_msgSend)(
                to, sel_getUid("stream:didOutputSampleBuffer:ofType:"), self, s, 0);
        }
        CFRelease(s);
        atomic_fetch_sub(&waiting, 1);
        [to release];
        [self release];
    });
}

static void *watch(void *p) {
    SOWScreen *s = p;
    pthread_setname_np("shared screen");
    BOOL gone = NO;
    while (!atomic_load(&s->over)) {
        @autoreleasepool {
            struct capture_read r = {s->stream, 200};
            int got = (int)SOWMediaCall(CAPTURE_READ, (uint64_t)&r);
            if (got < 0) {
                gone = YES;
                break;
            }
            if (got) [s give:&r];
        }
    }
    if (gone) {
        @autoreleasepool {
            LOG("what was shared is gone");
            id d = objc_loadWeakRetained(&s->delegate);
            ((void (*)(id, SEL, id, id))objc_msgSend)(
                d, sel_getUid("stream:didStopWithError:"), s,
                [NSError errorWithDomain:@"com.apple.ScreenCaptureKit.SCStreamErrorDomain" code:-3815 userInfo:nil]);
            [d release];
        }
    }
    return NULL;
}

- (BOOL)begin {
    if (stream) return YES;
    double t = CMTimeGetSeconds([configuration minimumFrameInterval]);
    char id[16];
    snprintf(id, sizeof id, "%u", shown->what.number);
    struct capture_open o = {shown->what.kind, id, shown->what.width, shown->what.height, .fps = t > 0 ? 1 / t : 30};
    stream = SOWMediaCall(CAPTURE_OPEN, (uint64_t)&o);
    atomic_store(&over, false);
    LOG("sharing %s", stream ? "begins" : "refused");
    if (stream && pthread_create(&thread, NULL, watch, self)) {
        SOWMediaCall(CAPTURE_CLOSE, stream);
        stream = 0;
    }
    return stream != 0;
}

- (void)end {
    if (!stream) return;
    atomic_store(&over, true);
    pthread_join(thread, NULL);
    SOWMediaCall(CAPTURE_CLOSE, stream);
    stream = 0;
    LOG("sharing ends");
}

- (void)startCaptureWithCompletionHandler:(void (^)(NSError *))done {
    done = [done copy];
    [self retain];
    dispatch_async(work, ^{
        BOOL ok = [self begin];
        if (done) {
            done(ok ? nil
                    : [NSError errorWithDomain:@"com.apple.ScreenCaptureKit.SCStreamErrorDomain"
                                          code:-3802
                                      userInfo:nil]);
        }
        [done release];
        [self release];
    });
}

- (void)stopCaptureWithCompletionHandler:(void (^)(NSError *))done {
    done = [done copy];
    [self retain];
    dispatch_async(work, ^{
        [self end];
        if (done) done(nil);
        [done release];
        [self release];
    });
}

- (void)updateConfiguration:(id)c completionHandler:(void (^)(NSError *))done {
    @synchronized(self) {
        [c retain];
        [configuration release];
        configuration = c;
    }
    if (done) done(nil);
}

- (void)updateContentFilter:(SOWShown *)f completionHandler:(void (^)(NSError *))done {
    done = [done copy];
    [self retain];
    [f retain];
    dispatch_async(work, ^{
        BOOL ran = stream != 0;
        [self end];
        [shown release];
        shown = f;
        if (ran) [self begin];
        if (done) done(nil);
        [done release];
        [self release];
    });
}

- (CMClockRef)synchronizationClock {
    return CMClockGetHostTimeClock();
}

- (void)dealloc {
    [self end];
    dispatch_release(work);
    if (queue) dispatch_release(queue);
    objc_destroyWeak(&delegate);
    objc_destroyWeak(&output);
    [shown release];
    [configuration release];
    CVPixelBufferPoolRelease(pool.pool);
    [super dealloc];
}

@end

// compat/media.m calls it when ScreenCaptureKit is there.
__attribute__((visibility("default"))) void SOWScreens(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class stream = NSClassFromString(@"SCStream"), picker = NSClassFromString(@"SCContentSharingPicker");
        if (!stream || !picker) return;
        class_replaceMethod(object_getClass(stream), @selector(alloc),
                            imp_implementationWithBlock(^id(Class me) { return [SOWScreen alloc]; }), "@@:");
        class_replaceMethod(object_getClass(picker), sel_getUid("sharedPicker"),
                            imp_implementationWithBlock(^id(Class me) { return [SOWPicker sharedPicker]; }), "@@:");
    });
}
