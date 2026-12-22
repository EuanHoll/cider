// Test aid: with SOW_UI=1 a script can ask Safari where things are and what its windows contain, through files in /private/tmp:
// a line written to sow-ask is answered in sow-answer. "where General" gives the middle of the control, toolbar item or text
// that says General, on the screen; "tree" logs the views of the front window; "value a.b" gives a key path of the application.
#import "sow.h"

static NSString *textOf(id v) {
    if ([v isKindOfClass:[NSPopUpButton class]]) return [v titleOfSelectedItem];
    if ([v isKindOfClass:[NSButton class]]) return [v title];
    return [v isKindOfClass:[NSTextField class]] ? [v stringValue] : [v isKindOfClass:[NSText class]] ? [v string] : nil;
}
@interface NSToolbarItem (UITest) - (NSView *)_enclosingView; @end
static BOOL is(NSString *a, NSString *b) { return [b hasSuffix:@"*"] ? [a hasPrefix:[b substringToIndex:b.length - 1]] : [a isEqualToString:b]; }
static NSView *find(NSView *v, NSString *text, int *skip) {
    if (v.isHiddenOrHasHiddenAncestor) return nil;
    if ((is(textOf(v), text) || is(NSStringFromClass([v class]), text) || is(v.accessibilityLabel, text)) && !(*skip)--) return v;
    for (NSView *s in v.subviews) { NSView *r = find(s, text, skip); if (r) return r; }
    return nil;
}
static NSArray *windows(void) { // the key window first, then the others as they lie on each other
    NSMutableArray *a = [NSMutableArray array]; if ([NSApp keyWindow]) [a addObject:[NSApp keyWindow]];
    for (NSWindow *w in [[NSApp orderedWindows] arrayByAddingObjectsFromArray:[NSApp windows]]) if (w.visible && ![a containsObject:w]) [a addObject:w];
    return a;
}
static NSString *where(NSString *text) {
    int skip = 0; NSRange h = [text rangeOfString:@"#" options:NSBackwardsSearch]; if (h.length) { skip = [text substringFromIndex:h.location + 1].intValue; text = [text substringToIndex:h.location]; }
    for (NSWindow *w in windows()) {
        NSView *v = nil;
        for (NSToolbarItem *i in w.toolbar.items) if (is(i.label, text) && [i _enclosingView].window) { v = [i _enclosingView]; break; }
        if (!v) v = find(w.contentView.superview, text, &skip); if (!v) continue;
        NSRect r = [w convertRectToScreen:[v convertRect:v.bounds toView:nil]];
        return [NSString stringWithFormat:@"%d %d %d %d", (int)NSMidX(r), (int)(NSMaxY([[NSScreen screens][0] frame]) - NSMidY(r)), (int)NSWidth(r), (int)NSHeight(r)];
    }
    return @"";
}
static void tree(NSView *v, int depth) {
    NSString *t = textOf(v); BOOL image = [v respondsToSelector:@selector(image)];
    fprintf(stderr, "[tree] %*s%s %s%s%s%s%s\n", depth * 2, "", object_getClassName(v), NSStringFromRect(v.frame).UTF8String, v.hidden ? " hidden" : "", v.translatesAutoresizingMaskIntoConstraints ? [v isKindOfClass:[NSBox class]] ? [NSString stringWithFormat:@" type %d border %d clear %d title %d", (int)[(NSBox *)v boxType], (int)[(NSBox *)v borderType], [(NSBox *)v isTransparent], (int)[(NSBox *)v titlePosition]].UTF8String : "" : " auto",
        t.length ? [NSString stringWithFormat:@" “%@” fits %@ font %g", t, NSStringFromSize(v.intrinsicContentSize), [(id)v respondsToSelector:@selector(font)] ? [[(id)v font] pointSize] : 0].UTF8String : "", image && [(id)v image] ? [NSString stringWithFormat:@" image %@ %@ %lu reps", [[(id)v image] name], NSStringFromSize([[(id)v image] size]), (unsigned long)[[(id)v image] representations].count].UTF8String : "");
    if (getenv("SOW_CONSTRAINTS") && !v.translatesAutoresizingMaskIntoConstraints) fprintf(stderr, "[tree] %*s| resists %g x %g hugs %g x %g\n", depth * 2, "", [v contentCompressionResistancePriorityForOrientation:0], [v contentCompressionResistancePriorityForOrientation:1], [v contentHuggingPriorityForOrientation:0], [v contentHuggingPriorityForOrientation:1]);
    if (getenv("SOW_CONSTRAINTS")) for (NSLayoutConstraint *c in v.constraints) fprintf(stderr, "[tree] %*s| %s\n", depth * 2, "", c.description.UTF8String);
    if ([v isKindOfClass:[NSStackView class]]) for (NSView *s in [(NSStackView *)v detachedViews]) { fprintf(stderr, "[tree] %*sdetached:\n", depth * 2 + 2, ""); tree(s, depth + 2); }
    for (NSView *s in v.subviews) tree(s, depth + 1);
}
static NSString *answer(NSString *q) {
    if ([q hasPrefix:@"where "]) return where([q substringFromIndex:6]);
    if ([q hasPrefix:@"value "]) return [[NSApp valueForKeyPath:[q substringFromIndex:6]] description] ?: @"nil";
    if ([q hasPrefix:@"default "]) return [[[NSUserDefaults standardUserDefaults] objectForKey:[q substringFromIndex:8]] description] ?: @"nil";
    if ([q hasPrefix:@"tree"]) { NSWindow *w = windows().firstObject; fprintf(stderr, "[tree] %s “%s” %s\n", object_getClassName(w), w.title.UTF8String, NSStringFromRect(w.frame).UTF8String); tree(w.contentView.superview, 1); return @"ok"; }
    return @"?";
}
__attribute__((constructor)) static void listen(void) {
    if (!getenv("SOW_UI") || getenv("SOW_SERVICE")) return;
    CFRunLoopTimerRef t = CFRunLoopTimerCreateWithHandler(NULL, 0, 0.1, 0, 0, ^(CFRunLoopTimerRef t) {
        NSString *q = [NSString stringWithContentsOfFile:@"/private/tmp/sow-ask" encoding:NSUTF8StringEncoding error:nil]; if (!q.length) return;
        unlink("/private/tmp/sow-ask"); NSString *a = nil;
        @try { a = answer([q stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]); } @catch (id e) { a = [e description]; }
        [a writeToFile:@"/private/tmp/sow-answer" atomically:YES encoding:NSUTF8StringEncoding error:nil];
    });
    CFRunLoopAddTimer(CFRunLoopGetMain(), t, kCFRunLoopCommonModes); CFRunLoopAddTimer(CFRunLoopGetMain(), t, (CFStringRef)NSEventTrackingRunLoopMode);
}
