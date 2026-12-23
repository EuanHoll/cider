// A page's element in full screen (a film's button): WebKit opens a window over the whole screen and calls two private methods of NSWindow
// that Darling does not have. Its public one does the same, without WebKit's animation; WebKit finishes when it hears that the window is there.
// On leaving, the page also tells Safari to stop reading text in the film (Live Text). WebKit has that switched off when it finds no VisionKit,
// but its page says it all the same, and Safari ends a page that asks for something switched off. So it is switched on here, as on every Mac.
// Another of WebKit's settings goes off here: decoding a film's sound in the page's process. That way refuses Opus with more than two channels,
// and with it the whole film (many on Wikipedia). In the GPU process it is ours to decode (media/renderers.m), with any number of channels.
#import "sow.h"
#import <AppKit/AppKit.h>

static BOOL isFull(NSWindow *w) { return (w.styleMask & NSWindowStyleMaskFullScreen) != 0; }
static void enter(NSWindow *w, SEL s, id sender) { if (!isFull(w)) [w toggleFullScreen:sender]; }
static void leave(NSWindow *w, SEL s, id sender) { if (isFull(w)) [w toggleFullScreen:sender]; }
@interface NSObject (Features) + (NSArray *)_features; - (NSString *)key; - (void)_setPeerConnectionEnabled:(BOOL)on; - (void)_setLogsPageMessagesToSystemConsoleEnabled:(BOOL)on; - (void)_setEnabled:(BOOL)e forFeature:(id)f; @end
// Off too: WebGPU. Darling's Metal reads none of its shaders yet, so pages stayed black; without it they take WebGL, which works.
static BOOL off(id f) { return [[f key] isEqual:@"AudioDecodingInContentProcessEnabled"] || [[f key] isEqual:@"WebGPUEnabled"]; }
static id (*old_init)(id, SEL);
static id initPreferences(id self, SEL s) {
    self = old_init(self, s); static id text; static NSMutableArray *no; static dispatch_once_t once;
    dispatch_once(&once, ^{ for (id f in [[self class] respondsToSelector:@selector(_features)] ? [[self class] _features] : nil) { if ([[f key] isEqual:@"TextRecognitionInVideosEnabled"]) text = [f retain]; if (off(f)) { if (!no) no = [NSMutableArray new]; [no addObject:f]; } } });
    if (text) [self _setEnabled:YES forFeature:text]; for (id f in no) [self _setEnabled:NO forFeature:f]; [self _setPeerConnectionEnabled:NO]; if (getenv("SOW_FILMLOG") && [self respondsToSelector:@selector(_setLogsPageMessagesToSystemConsoleEnabled:)]) [self _setLogsPageMessagesToSystemConsoleEnabled:YES]; return self;
}
// Calls between browsers (WebRTC) need Apple's Network framework for their connections, which Darling does not have; WebKit's network process
// ended at the first one, and with it all loading. So pages are told that this browser has no such calls. Many only ask to recognise robots.
static void (*old_set)(id, SEL, BOOL, id); static void set(id self, SEL s, BOOL on, id f) { old_set(self, s, on && !off(f), f); }  // Safari sets them all again
static void (*old_calls)(id, SEL, BOOL); static void setCalls(id self, SEL s, BOOL on) { old_calls(self, s, NO); }
__attribute__((constructor)) static void start(void) {
    Class c = objc_getClass("NSWindow"); if (c) class_addMethod(c, sel_getUid("enterFullScreenMode:"), (IMP)enter, "v@:@"), class_addMethod(c, sel_getUid("exitFullScreenMode:"), (IMP)leave, "v@:@");
    Method m = class_getInstanceMethod(objc_getClass("WKPreferences"), @selector(init)); if (m) old_init = (void *)method_setImplementation(m, (IMP)initPreferences);
    m = class_getInstanceMethod(objc_getClass("WKPreferences"), @selector(_setEnabled:forFeature:)); if (m) old_set = (void *)method_setImplementation(m, (IMP)set);
    m = class_getInstanceMethod(objc_getClass("WKPreferences"), sel_getUid("_setPeerConnectionEnabled:")); if (m) old_calls = (void *)method_setImplementation(m, (IMP)setCalls);
}
