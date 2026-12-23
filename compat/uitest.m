// Test aid: with SOW_UI=1 a script can ask Safari where things are and what its windows contain, through files in /private/tmp:
// a line written to sow-ask is answered in sow-answer. "where General" gives the middle of the control, toolbar item or text
// that says General, on the screen; "tree" logs the views of the front window (L: with a layer, O: opaque), "tree 1" of the next; "layers CLASS" the layers of a view; "value a.b" gives a key path of the application.
#import "sow.h"
#import <QuartzCore/QuartzCore.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <objc/runtime.h>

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
    fprintf(stderr, "[tree] %*s%s%s%s %s%s%s%s%s\n", depth * 2, "", object_getClassName(v), v.layer ? " L" : "", v.isOpaque ? " O" : "", NSStringFromRect(v.frame).UTF8String, v.hidden ? " hidden" : "", v.translatesAutoresizingMaskIntoConstraints ? [v isKindOfClass:[NSBox class]] ? [NSString stringWithFormat:@" type %d border %d clear %d title %d", (int)[(NSBox *)v boxType], (int)[(NSBox *)v borderType], [(NSBox *)v isTransparent], (int)[(NSBox *)v titlePosition]].UTF8String : "" : " auto",
        t.length ? [NSString stringWithFormat:@" “%@” fits %@ font %g", t, NSStringFromSize(v.intrinsicContentSize), [(id)v respondsToSelector:@selector(font)] ? [[(id)v font] pointSize] : 0].UTF8String : "", image && [(id)v image] ? [NSString stringWithFormat:@" image %@ %@ %lu reps", [[(id)v image] name], NSStringFromSize([[(id)v image] size]), (unsigned long)[[(id)v image] representations].count].UTF8String : "");
    if (getenv("SOW_CONSTRAINTS") && !v.translatesAutoresizingMaskIntoConstraints) fprintf(stderr, "[tree] %*s| resists %g x %g hugs %g x %g\n", depth * 2, "", [v contentCompressionResistancePriorityForOrientation:0], [v contentCompressionResistancePriorityForOrientation:1], [v contentHuggingPriorityForOrientation:0], [v contentHuggingPriorityForOrientation:1]);
    if (getenv("SOW_CONSTRAINTS")) for (NSLayoutConstraint *c in v.constraints) fprintf(stderr, "[tree] %*s| %s\n", depth * 2, "", c.description.UTF8String);
    if ([v isKindOfClass:[NSStackView class]]) for (NSView *s in [(NSStackView *)v detachedViews]) { fprintf(stderr, "[tree] %*sdetached:\n", depth * 2 + 2, ""); tree(s, depth + 2); }
    for (NSView *s in v.subviews) tree(s, depth + 1);
}
static void layers(CALayer *l, int depth) {
    CATransform3D t = l.transform, u = l.sublayerTransform; NSString *more = [NSString stringWithFormat:@"%@%@%@%@%@", l.geometryFlipped ? @" flipped" : @"", l.hidden ? @" hidden" : @"", l.masksToBounds ? @" clips" : @"", l.contents ? @" picture" : @"", l.opacity < 1 ? [NSString stringWithFormat:@" opacity %g", l.opacity] : @""];
    if (!CATransform3DIsIdentity(t)) more = [more stringByAppendingFormat:@" transform (%g %g %g %g, %g %g)", t.m11, t.m12, t.m21, t.m22, t.m41, t.m42]; if (!CATransform3DIsIdentity(u)) more = [more stringByAppendingFormat:@" for its own (%g %g, %g %g)", u.m11, u.m22, u.m41, u.m42];
    fprintf(stderr, "[layers] %*s%s of %s position %g,%g anchor %g,%g bounds %s z %g%s%s%s\n", depth * 2, "", object_getClassName(l), l.delegate ? object_getClassName(l.delegate) : "-", l.position.x, l.position.y, l.anchorPoint.x, l.anchorPoint.y, NSStringFromRect(l.bounds).UTF8String, l.zPosition, more.UTF8String, l.animationKeys.count ? " moving " : "", l.animationKeys.count ? [l.animationKeys componentsJoinedByString:@","].UTF8String : "");
    for (CALayer *s in l.sublayers) layers(s, depth + 1);
}
// "objects": how many of each class are alive, and the bytes of each: asked before and after something it shows what stayed behind.
struct tally { Class *of; int n; int *count; size_t *bytes; size_t plain, blocks; };
static kern_return_t reader(task_t t, vm_address_t at, vm_size_t size, void **here) { *here = (void *)at; return 0; }
static void tallied(task_t t, void *info, unsigned type, vm_range_t *r, unsigned n) {
    struct tally *c = info; for (unsigned i = 0; i < n; i++) {
        size_t size = r[i].size; uintptr_t isa = size >= 16 ? *(uintptr_t *)r[i].address & 0x7ffffffffff8 : 0; int lo = 0, hi = c->n; while (lo < hi) { int m = (lo + hi) / 2; if ((uintptr_t)c->of[m] < isa) lo = m + 1; else hi = m; }
        if (lo < c->n && (uintptr_t)c->of[lo] == isa) c->count[lo]++, c->bytes[lo] += size; else c->blocks++, c->plain += size;
    }
}
static int byAddress(const void *a, const void *b) { uintptr_t x = *(uintptr_t *)a, y = *(uintptr_t *)b; return x < y ? -1 : x > y; }
static NSString *objects(void) {
    int n = objc_getClassList(NULL, 0); Class *all = malloc((n + 1) * sizeof *all); n = MIN(n, objc_getClassList(all, n)); qsort(all, n, sizeof *all, byAddress); struct tally c = { all, n, calloc(n, sizeof(int)), calloc(n, sizeof(size_t)), 0, 0 };
    vm_address_t *zones; unsigned count = 0; malloc_get_all_zones(mach_task_self(), reader, &zones, &count);
    for (unsigned i = 0; i < count; i++) { malloc_zone_t *z = (malloc_zone_t *)zones[i]; if (z->introspect && z->introspect->enumerator) z->introspect->enumerator(mach_task_self(), &c, MALLOC_PTR_IN_USE_RANGE_TYPE, zones[i], reader, tallied); }
    NSMutableString *r = [NSMutableString stringWithFormat:@"%zu %zu -\n", c.blocks, c.plain]; for (int i = 0; i < n; i++) if (c.count[i]) [r appendFormat:@"%d %zu %s\n", c.count[i], c.bytes[i], class_getName(all[i])]; free(all); free(c.count); free(c.bytes); return r;
}
static NSString *answer(NSString *q) {
    if ([q hasPrefix:@"where "]) return where([q substringFromIndex:6]);
    if ([q hasPrefix:@"value "]) return [[NSApp valueForKeyPath:[q substringFromIndex:6]] description] ?: @"nil";
    if ([q isEqual:@"objects"]) return objects();
    if ([q hasPrefix:@"default "]) return [[[NSUserDefaults standardUserDefaults] objectForKey:[q substringFromIndex:8]] description] ?: @"nil";
    if ([q hasPrefix:@"tree"]) { NSUInteger at = q.length > 5 ? [q substringFromIndex:5].intValue : 0; NSWindow *w = at < windows().count ? windows()[at] : nil; fprintf(stderr, "[tree] %s “%s” %s\n", object_getClassName(w), w.title.UTF8String, NSStringFromRect(w.frame).UTF8String); tree(w.contentView.superview, 1); return @"ok"; }
    if ([q hasPrefix:@"layers "]) { int skip = 0; for (NSWindow *w in windows()) { NSView *v = find(w.contentView.superview, [q substringFromIndex:7], &skip); if (v) { layers(v.layer, 0); return @"ok"; } } }     // of the first view with that class or text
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
