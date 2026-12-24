// What NSWorkspace and others ask of the system: showing files, opening addresses, notes, the dark mode.
#import "AppKitBackend.h"

// Files are shown in Windows' Explorer. Opening one shows it there as well: whether a program from the internet
// should start is for the user and Windows to say.
static BOOL reveal(NSString *path) {
    return path.length && W(WIN_REVEAL, .p = (void *)[[path stringByStandardizingPath] fileSystemRepresentation]);
}

static void reveal_all(id self, SEL s, NSArray *urls) {
    for (NSURL *u in urls)
        if ([u isFileURL] && reveal([u path])) return;
}

static BOOL reveal_in(id self, SEL s, NSString *path, NSString *root) { return reveal([path length] ? path : root); }

static BOOL open_file(id self, SEL s, NSString *path) { return reveal(path); }

// For compat/notifications.m
static void show_note(id self, SEL s, NSString *title, NSString *text, long number) {
    NSMutableData *d = [NSMutableData data];
    [d appendBytes:[title ?: @"" UTF8String] length:strlen([title ?: @"" UTF8String]) + 1];
    [d appendBytes:[text ?: @"" UTF8String] length:strlen([text ?: @"" UTF8String]) + 1];
    W(WIN_NOTE, .p = [d mutableBytes], .a = number);
}

// For compat/printing.m
static BOOL open_pdf(id self, SEL s, NSString *path) {
    return W(WIN_PDF, .p = (void *)[path fileSystemRepresentation]) != 0;
}

// For compat/location.m
static int find_place(id self, SEL s, double *to, BOOL again) { return (int)W(WIN_PLACE, .a = again, .p = to); }

// For compat/livetext.m, from any thread
static long read_text(id self, SEL s, void *question) { return W(WIN_READ, .p = question); }

static BOOL (*old_open_url)(id, SEL, NSURL *);

static BOOL open_url(id self, SEL s, NSURL *u) {
    if (W(WIN_WRITE_TO, .p = (void *)([[u absoluteString] UTF8String] ?: ""))) return YES;
    return [u isFileURL] ? reveal([u path]) : old_open_url ? old_open_url(self, s, u) : NO;
}

// A Mac's dark mode is the user default AppleInterfaceStyle. Windows' setting stands in for it as long as nothing
// else is stored there.
static NSAppearance *(*old_look)(id, SEL);

static NSAppearance *system_look(id self, SEL s) {
    static int last;
    int now = (int)W(WIN_DARK);
    if (now != last) {
        last = now;
        [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"AppleInterfaceStyle" : now ? @"Dark" : @"Light"}];
    }
    return old_look(self, s);
}

__attribute__((constructor)) static void explorer(void) {
    Method look = class_getInstanceMethod([NSApplication class], sel_registerName("_deriveSystemAppearance"));
    if (look) {
        old_look = (void *)method_getImplementation(look);
        method_setImplementation(look, (IMP)system_look);
    }
    class_replaceMethod([NSSavePanel class], @selector(beginSheetModalForWindow:completionHandler:), (IMP)begin_files,
                        "v@:@@");
    class_replaceMethod([NSSavePanel class], @selector(beginWithCompletionHandler:), (IMP)begin_files_alone, "v@:@");
    Class c = objc_getClass("MacWorkspace") ?: [NSWorkspace class];
    Method m = class_getInstanceMethod(c, @selector(openURL:));
    old_open_url = m ? (void *)method_getImplementation(m) : NULL;
    class_replaceMethod(c, sel_registerName("_ciderNote:text:number:"), (IMP)show_note, "v@:@@q");
    class_replaceMethod(c, sel_registerName("_ciderPDF:"), (IMP)open_pdf, "c@:@");
    class_replaceMethod(c, sel_registerName("_ciderPlace:again:"), (IMP)find_place, "i@:^dc");
    class_replaceMethod(c, sel_registerName("_ciderRead:"), (IMP)read_text, "q@:^v");
    class_replaceMethod(c, @selector(openURL:), (IMP)open_url, "c@:@");
    class_replaceMethod(c, @selector(openFile:), (IMP)open_file, "c@:@");
    class_replaceMethod(c, @selector(activateFileViewerSelectingURLs:), (IMP)reveal_all, "v@:@");
    class_replaceMethod(c, @selector(selectFile:inFileViewerRootedAtPath:), (IMP)reveal_in, "c@:@@");
}
