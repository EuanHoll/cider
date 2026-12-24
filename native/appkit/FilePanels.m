// Choosing files: Windows' own dialogs in place of the Mac's panels. A pop-up button that the program added to the
// panel, such as Safari's file format, comes along.
#import "AppKitBackend.h"

@interface NSSavePanel (Backend)
- (void)_setAcceptedPaths:(NSArray *)paths;
- (BOOL)_validatePaths:(NSArray *)paths;
- (NSString *)_nameWithAllowedExtension:(NSString *)name;
@end

static NSPopUpButton *choices(NSView *v) {
    if ([v isKindOfClass:[NSPopUpButton class]]) return (id)v;
    for (NSView *s in [v subviews]) {
        NSPopUpButton *b = choices(s);
        if (b) return b;
    }
    return nil;
}

static const uint16_t *utf16(NSString *s) {
    return [s length] ? [[s stringByAppendingString:@"\0"] dataUsingEncoding:NSUTF16LittleEndianStringEncoding].bytes
                      : NULL;
}

static int64_t show_files(NSSavePanel *p, NSWindow *owner) {
    BOOL open = [p isKindOfClass:[NSOpenPanel class]];
    NSOpenPanel *o = open ? (id)p : nil;
    NSPopUpButton *b = choices([p accessoryView]);
    NSMutableArray *types = [NSMutableArray array];
    // With a dot: a kind that is not an extension, so any file
    for (NSString *t in [p allowedFileTypes]) {
        if ([t rangeOfString:@"."].length) {
            [types removeAllObjects];
            break;
        }
        [types addObject:t];
    }
    // Windows has its own words for these
    NSString *prompt = [p prompt];
    if ([@[ @"Open", @"Save" ] containsObject:prompt ?: @""]) prompt = nil;
    struct win_files f = {(open ? 0 : FILES_SAVE) | ([o allowsMultipleSelection] ? FILES_MANY : 0) |
                              (open && ![o canChooseFiles] ? FILES_FOLDERS : 0),
                          b ? MAX([b indexOfSelectedItem], 0) : 0,
                          utf16([p message]),
                          utf16(prompt),
                          open ? NULL : utf16([p nameFieldStringValue]),
                          utf16([types componentsJoinedByString:@";"]),
                          b ? utf16([[b itemTitles] componentsJoinedByString:@"\n"]) : NULL,
                          [[p directoryURL] fileSystemRepresentation]};
    WindowsWindow *w = platform(owner);
    return W(WIN_FILES, .window = w ? handle(w) : 0, .p = &f);
}

// NO: the dialog is still open
static BOOL files_chosen(NSSavePanel *p, int64_t n, NSInteger *code) {
    NSMutableData *d = [NSMutableData dataWithLength:1 << 20];
    int64_t size = W(WIN_FILES_ANSWER, .a = n, .p = [d mutableBytes], .b = [d length]);
    if (size < 0) return NO;
    *code = NSModalResponseCancel;
    if (!size || size > [d length]) return YES;
    const char *s = [d bytes], *end = s + size;
    int choice = atoi(s);
    NSMutableArray *paths = [NSMutableArray array];
    for (s += strlen(s) + 1; s < end; s += strlen(s) + 1) {
        NSString *path = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:s length:strlen(s)];
        if (path) [paths addObject:path];
    }
    if (![paths count]) return YES;
    if (![p isKindOfClass:[NSOpenPanel class]]) {
        NSString *path = [paths firstObject], *name = [path lastPathComponent],
                 *was = [[p allowedFileTypes] firstObject];
        NSPopUpButton *b = choices([p accessoryView]);
        if (b && choice != [b indexOfSelectedItem] && choice < [b numberOfItems]) {
            [b selectItemAtIndex:choice];
            if ([b action]) [NSApp sendAction:[b action] to:[b target] from:b];
            // Windows added the old format's
            if ([was length] && [[name pathExtension] isEqual:was] && ![[p allowedFileTypes] containsObject:was])
                name = [name stringByDeletingPathExtension];
        }
        name = [p _nameWithAllowedExtension:name];
        [p setNameFieldStringValue:name];
        path = [[path stringByDeletingLastPathComponent] stringByAppendingPathComponent:name];
        paths = [NSMutableArray arrayWithObject:path];
    }
    if (![p _validatePaths:paths]) return YES;
    [p setDirectory:[[paths firstObject] stringByDeletingLastPathComponent]];
    [p _setAcceptedPaths:paths];
    *code = NSModalResponseOK;
    return YES;
}

// Windows keeps the user's clicks from the owner meanwhile; everything else goes on
NSInteger choose_files(NSSavePanel *p) {
    NSInteger code;
    int64_t n = show_files(p, [NSApp keyWindow] ?: [NSApp mainWindow]);
    while (!files_chosen(p, n, &code)) {
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny
                                        untilDate:[NSDate dateWithTimeIntervalSinceNow:.05]
                                           inMode:NSModalPanelRunLoopMode
                                          dequeue:YES];
        if (e) [NSApp sendEvent:e];
    }
    return code;
}

void begin_files(NSSavePanel *self, SEL s, NSWindow *owner, void (^handler)(NSModalResponse)) {
    int64_t n = show_files(self, owner);
    handler = [handler copy];
    NSTimer *t = [NSTimer timerWithTimeInterval:.05
                                        repeats:YES
                                          block:^(NSTimer *t) {
                                              NSInteger code;
                                              if (!files_chosen(self, n, &code)) return;
                                              [[self retain] autorelease];
                                              [t invalidate];
                                              if (handler) {
                                                  handler(code);
                                                  [handler release];
                                              }
                                          }];
    [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
}

void begin_files_alone(NSSavePanel *self, SEL s, void (^handler)(NSModalResponse)) {
    begin_files(self, s, [NSApp keyWindow] ?: [NSApp mainWindow], handler);
}
