// A page's element in full screen (a film's button): WebKit opens a window over the whole screen and calls two
// private methods of NSWindow that Darling does not have. Its public one does the same, without WebKit's animation;
// WebKit finishes when it hears that the window is there. On leaving, the page also tells Safari to stop reading text
// in the film (Live Text). WebKit has that switched off when it finds no VisionKit, but its page says it all the
// same, and Safari ends a page that asks for something switched off. So it is switched on here, as on every Mac.
// Another of WebKit's settings goes off here: decoding a film's sound in the page's process. That way refuses Opus
// with more than two channels, and with it the whole film (many on Wikipedia). In the GPU process it is ours to
// decode (media/soundrenderer.m), with any number of channels.
#import "sow.h"
#import <AppKit/AppKit.h>
#include "../native/media/media.h"

static BOOL isFull(NSWindow *w) { return (w.styleMask & NSWindowStyleMaskFullScreen) != 0; }

static void enter(NSWindow *w, SEL s, id sender) {
    if (!isFull(w)) [w toggleFullScreen:sender];
}

static void leave(NSWindow *w, SEL s, id sender) {
    if (isFull(w)) [w toggleFullScreen:sender];
}

@interface NSObject (Features)
+ (NSArray *)_features;
- (NSString *)key;
- (void)_setLogsPageMessagesToSystemConsoleEnabled:(BOOL)on;
- (void)_setEnabled:(BOOL)e forFeature:(id)f;
@end
// Off too: WebGPU. Darling's Metal reads none of its shaders yet, so pages stayed black; without it they take WebGL,
// which works. And HEVC in calls between browsers, where Windows cannot make and read it (it needs a card that does,
// and Microsoft's extension): the far side would choose it, and see nothing. To find out, an encoder is opened, which
// takes too long for a start: it is done a little later, for the next one, and once a week.
static NSString *const calls = @"CiderCallsWithHEVC"; // [can, when it was asked]
__attribute__((visibility("hidden"))) int64_t SOWWindowsMedia(uint32_t what, uint64_t argument);

static BOOL off(id f) {
    static BOOL without;
    static dispatch_once_t once;
    NSString *k = [f key];
    dispatch_once(&once, ^{
        NSArray *said = [[NSUserDefaults standardUserDefaults] arrayForKey:calls];
        double now = [NSDate timeIntervalSinceReferenceDate];
        without = said.count != 2 || ![said[0] boolValue];
        if (said.count == 2 && fabs(now - [said[1] doubleValue]) < 7 * 86400) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC),
                       dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
                           BOOL can = SOWWindowsMedia(MEDIA_HAS, MEDIA_HEVC) == 1 &&
                                      SOWWindowsMedia(MEDIA_ENCODES, MEDIA_HEVC) == 1;
                           [[NSUserDefaults standardUserDefaults] setObject:@[ @(can), @(now) ] forKey:calls];
                       });
    });
    return [k isEqual:@"AudioDecodingInContentProcessEnabled"] || [k isEqual:@"WebGPUEnabled"] ||
           (without && [k isEqual:@"WebRTCH265CodecEnabled"]);
}

static id (*old_init)(id, SEL);

static id initPreferences(id self, SEL s) {
    self = old_init(self, s);
    static id text;
    static NSMutableArray *no;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (id f in [[self class] respondsToSelector:@selector(_features)] ? [[self class] _features] : nil) {
            if ([[f key] isEqual:@"TextRecognitionInVideosEnabled"]) text = [f retain];
            if (off(f)) {
                if (!no) no = [NSMutableArray new];
                [no addObject:f];
            }
        }
    });
    if (text) [self _setEnabled:YES forFeature:text];
    for (id f in no)
        [self _setEnabled:NO forFeature:f];
    if (getenv("SOW_FILMLOG") && [self respondsToSelector:@selector(_setLogsPageMessagesToSystemConsoleEnabled:)])
        [self _setLogsPageMessagesToSystemConsoleEnabled:YES];
    return self;
}

// Safari sets them all again
static void (*old_set)(id, SEL, BOOL, id);

static void set(id self, SEL s, BOOL on, id f) { old_set(self, s, on && !off(f), f); }

__attribute__((constructor)) static void start(void) {
    Class c = objc_getClass("NSWindow");
    if (c) {
        class_addMethod(c, sel_getUid("enterFullScreenMode:"), (IMP)enter, "v@:@");
        class_addMethod(c, sel_getUid("exitFullScreenMode:"), (IMP)leave, "v@:@");
    }
    Method m = class_getInstanceMethod(objc_getClass("WKPreferences"), @selector(init));
    if (m) old_init = (void *)method_setImplementation(m, (IMP)initPreferences);
    m = class_getInstanceMethod(objc_getClass("WKPreferences"), @selector(_setEnabled:forFeature:));
    if (m) old_set = (void *)method_setImplementation(m, (IMP)set);
}
