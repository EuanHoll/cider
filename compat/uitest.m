// Test aid: with SOW_UI=1 a script can ask Safari where things are and what its windows contain, through files in
// /private/tmp: a line written to sow-ask is answered in sow-answer. "where General" gives the middle of the control,
// toolbar item or text that says General, on the screen; "do File/New Tab" chooses a menu item; "class NAME" lists
// its methods; "islands" counts the SwiftUI views in the windows; "tree" logs the views of the front window (L: with
// a layer, O: opaque), "tree 1" of the next; "layers CLASS" the layers of a view; "constraints CLASS" its
// constraints; "value a.b" gives a key path of the application, "set a.b=1" sets it, "tips" the places of tool tips.
#import "sow.h"
#import <QuartzCore/QuartzCore.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <objc/runtime.h>

static NSString *textOf(id v) {
    if ([v isKindOfClass:[NSPopUpButton class]]) return [v titleOfSelectedItem];
    if ([v isKindOfClass:[NSButton class]]) return [v title];
    return [v isKindOfClass:[NSTextField class]] ? [v stringValue]
           : [v isKindOfClass:[NSText class]]    ? [v string]
                                                 : nil;
}

@interface NSToolbarItem (UITest)
- (NSView *)_enclosingView;
@end

static BOOL is(NSString *a, NSString *b) {
    return [b hasSuffix:@"*"] ? [a hasPrefix:[b substringToIndex:b.length - 1]] : [a isEqualToString:b];
}

static NSView *find(NSView *v, NSString *text, int *skip) {
    if (v.isHiddenOrHasHiddenAncestor) return nil;
    if ((is(textOf(v), text) || is(NSStringFromClass([v class]), text) || is(v.accessibilityLabel, text)) && !(*skip)--)
        return v;
    for (NSView *s in v.subviews) {
        NSView *r = find(s, text, skip);
        if (r) return r;
    }
    return nil;
}

// The key window first, then the others as they lie on each other
static NSArray *windows(void) {
    NSMutableArray *a = [NSMutableArray array];
    if ([NSApp keyWindow]) [a addObject:[NSApp keyWindow]];
    for (NSWindow *w in [[NSApp orderedWindows] arrayByAddingObjectsFromArray:[NSApp windows]])
        if (w.visible && ![a containsObject:w]) [a addObject:w];
    return a;
}

static NSString *where(NSString *text) {
    int skip = 0;
    NSRange h = [text rangeOfString:@"#" options:NSBackwardsSearch];
    if (h.length) {
        skip = [text substringFromIndex:h.location + 1].intValue;
        text = [text substringToIndex:h.location];
    }
    for (NSWindow *w in windows()) {
        NSView *v = nil;
        for (NSToolbarItem *i in w.toolbar.items) {
            if (is(i.label, text) && [i _enclosingView].window) {
                v = [i _enclosingView];
                break;
            }
        }
        if (!v) v = find(w.contentView.superview, text, &skip);
        if (!v) continue;
        NSRect r = [w convertRectToScreen:[v convertRect:v.bounds toView:nil]];
        return [NSString stringWithFormat:@"%d %d %d %d", (int)NSMidX(r),
                                          (int)(NSMaxY([[NSScreen screens][0] frame]) - NSMidY(r)), (int)NSWidth(r),
                                          (int)NSHeight(r)];
    }
    return @"";
}

static void tree(NSView *v, int depth) {
    NSString *t = textOf(v);
    BOOL image = [v respondsToSelector:@selector(image)];
    fprintf(stderr, "[tree] %*s%s%s%s %s%s%s%s%s\n", depth * 2, "", object_getClassName(v), v.layer ? " L" : "",
            v.isOpaque ? " O" : "", NSStringFromRect(v.frame).UTF8String, v.hidden ? " hidden" : "",
            v.translatesAutoresizingMaskIntoConstraints
                ? [v isKindOfClass:[NSBox class]]
                      ? [NSString stringWithFormat:@" type %d border %d clear %d title %d", (int)[(NSBox *)v boxType],
                                                   (int)[(NSBox *)v borderType], [(NSBox *)v isTransparent],
                                                   (int)[(NSBox *)v titlePosition]]
                            .UTF8String
                      : ""
                : " auto",
            t.length
                ? [NSString stringWithFormat:@" “%@” fits %@ font %g", t, NSStringFromSize(v.intrinsicContentSize),
                                             [(id)v respondsToSelector:@selector(font)] ? [[(id)v font] pointSize] : 0]
                      .UTF8String
                : "",
            image && [(id)v image] ? [NSString stringWithFormat:@" image %@ %@ %lu reps", [[(id)v image] name],
                                                                NSStringFromSize([[(id)v image] size]),
                                                                (unsigned long)[[(id)v image] representations].count]
                                         .UTF8String
                                   : "");
    if (getenv("SOW_CONSTRAINTS") && !v.translatesAutoresizingMaskIntoConstraints) {
        fprintf(stderr, "[tree] %*s| resists %g x %g hugs %g x %g\n", depth * 2, "",
                [v contentCompressionResistancePriorityForOrientation:0],
                [v contentCompressionResistancePriorityForOrientation:1], [v contentHuggingPriorityForOrientation:0],
                [v contentHuggingPriorityForOrientation:1]);
    }
    if (getenv("SOW_CONSTRAINTS")) {
        for (NSLayoutConstraint *c in v.constraints)
            fprintf(stderr, "[tree] %*s| %s\n", depth * 2, "", c.description.UTF8String);
    }
    if ([v isKindOfClass:[NSStackView class]]) {
        for (NSView *s in [(NSStackView *)v detachedViews]) {
            fprintf(stderr, "[tree] %*sdetached:\n", depth * 2 + 2, "");
            tree(s, depth + 2);
        }
    }
    for (NSView *s in v.subviews)
        tree(s, depth + 1);
}

static void texts(NSView *v) {
    if (v.isHiddenOrHasHiddenAncestor) return;
    for (NSView *x in v.subviews)
        texts(x);
    if ([v isKindOfClass:[NSButton class]] && [(NSButton *)v title].length) {
        NSButton *b = (id)v;
        fprintf(
            stderr, "[tree] button “%s” %s%s tint %s %s\n", b.title.UTF8String, b.enabled ? "" : "off ",
            b.bordered ? "" : "bare", b.contentTintColor.description.UTF8String,
            [[b.attributedTitle description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "].UTF8String);
    }
    if (![v isKindOfClass:[NSTextField class]] || NSIsEmptyRect(v.visibleRect)) return;
    NSTextField *f = (id)v;
    NSColor *c = [f.textColor colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
    fprintf(stderr, "[tree] %s “%s” grey “%s” “%s” %s %g %g %g %g alpha %g in %s, %s\n", object_getClassName(v),
            f.stringValue.UTF8String, f.placeholderString.UTF8String, f.placeholderAttributedString.string.UTF8String,
            f.textColor.description.UTF8String, c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent,
            v.alphaValue, object_getClassName(v.superview), v.effectiveAppearance.name.UTF8String);
}

@interface NSTrackingArea (SOWTips)
- (BOOL)_isToolTip;
@end

// Where the tool tips of a window are
static void tips(NSView *v) {
    if (v.hidden) return;
    for (NSTrackingArea *a in v.trackingAreas) {
        if (a._isToolTip) {
            fprintf(stderr, "[tree] %s %s shows %s “%s”\n", object_getClassName(v),
                    NSStringFromRect([v convertRect:v.bounds toView:nil]).UTF8String,
                    NSStringFromRect(a.rect).UTF8String, [a.owner description].UTF8String);
        }
    }
    for (NSView *x in v.subviews)
        tips(x);
}

static BOOL blank(id c) {
    if (CFGetTypeID((CFTypeRef)c) != CGImageGetTypeID()) return NO;
    CFDataRef d = CGDataProviderCopyData(CGImageGetDataProvider((CGImageRef)c));
    if (!d) return NO;
    const char *p = (void *)CFDataGetBytePtr(d);
    CFIndex n = CFDataGetLength(d);
    BOOL none = n && !p[0] && !memcmp(p, p + 1, n - 1);
    CFRelease(d);
    return none;
}

static void layers(CALayer *l, int depth) {
    CATransform3D t = l.transform, u = l.sublayerTransform;
    NSString *more =
        [NSString stringWithFormat:@"%@%@%@%@%@%@", l.geometryFlipped ? @" flipped" : @"", l.hidden ? @" hidden" : @"",
                                   l.masksToBounds ? @" clips" : @"",
                                   l.cornerRadius ? [NSString stringWithFormat:@" round %g", l.cornerRadius] : @"",
                                   l.contents ? blank(l.contents) ? @" empty picture" : @" picture" : @"",
                                   l.opacity < 1 ? [NSString stringWithFormat:@" opacity %g", l.opacity] : @""];
    if (!CATransform3DIsIdentity(t)) {
        more =
            [more stringByAppendingFormat:@" transform (%g %g %g %g, %g %g)", t.m11, t.m12, t.m21, t.m22, t.m41, t.m42];
    }
    if (!CATransform3DIsIdentity(u))
        more = [more stringByAppendingFormat:@" for its own (%g %g, %g %g)", u.m11, u.m22, u.m41, u.m42];
    if (l.mask) more = [more stringByAppendingString:@" mask"];
    if (l.filters.count || l.backgroundFilters.count || l.compositingFilter)
        more = [more stringByAppendingFormat:@" filters %@ %@ %@", l.filters, l.backgroundFilters, l.compositingFilter];
    if (l.backgroundColor) {
        const CGFloat *c = CGColorGetComponents(l.backgroundColor);
        more = [more stringByAppendingString:@" colour"];
        for (size_t i = 0; c && i < CGColorGetNumberOfComponents(l.backgroundColor); i++)
            more = [more stringByAppendingFormat:@" %.2g", c[i]];
    }
    fprintf(stderr, "[layers] %*s%s of %s position %g,%g anchor %g,%g bounds %s z %g%s%s%s\n", depth * 2, "",
            object_getClassName(l), l.delegate ? object_getClassName(l.delegate) : "-", l.position.x, l.position.y,
            l.anchorPoint.x, l.anchorPoint.y, NSStringFromRect(l.bounds).UTF8String, l.zPosition, more.UTF8String,
            l.animationKeys.count ? " moving " : "",
            l.animationKeys.count ? [l.animationKeys componentsJoinedByString:@","].UTF8String : "");
    if (l.mask) layers(l.mask, depth + 3);
    for (CALayer *s in l.sublayers)
        layers(s, depth + 1);
}

// "objects": how many of each class are alive, and the bytes of each: asked before and after something it shows what
// stayed behind.
struct tally {
    Class *of;
    int n;
    int *count;
    size_t *bytes;
    size_t plain, blocks;
};

static kern_return_t reader(task_t t, vm_address_t at, vm_size_t size, void **here) {
    *here = (void *)at;
    return 0;
}

static void tallied(task_t t, void *info, unsigned type, vm_range_t *r, unsigned n) {
    struct tally *c = info;
    for (unsigned i = 0; i < n; i++) {
        size_t size = r[i].size;
        uintptr_t isa = size >= 16 ? *(uintptr_t *)r[i].address & 0x7ffffffffff8 : 0;
        int lo = 0, hi = c->n;
        while (lo < hi) {
            int m = (lo + hi) / 2;
            if ((uintptr_t)c->of[m] < isa)
                lo = m + 1;
            else
                hi = m;
        }
        if (lo < c->n && (uintptr_t)c->of[lo] == isa) {
            c->count[lo]++;
            c->bytes[lo] += size;
        } else {
            c->blocks++;
            c->plain += size;
        }
    }
}

static int byAddress(const void *a, const void *b) {
    uintptr_t x = *(uintptr_t *)a, y = *(uintptr_t *)b;
    return x < y ? -1 : x > y;
}

static NSString *objects(void) {
    int n = objc_getClassList(NULL, 0);
    Class *all = malloc((n + 1) * sizeof *all);
    n = MIN(n, objc_getClassList(all, n));
    qsort(all, n, sizeof *all, byAddress);
    struct tally c = {all, n, calloc(n, sizeof(int)), calloc(n, sizeof(size_t)), 0, 0};
    vm_address_t *zones;
    unsigned count = 0;
    malloc_get_all_zones(mach_task_self(), reader, &zones, &count);
    for (unsigned i = 0; i < count; i++) {
        malloc_zone_t *z = (malloc_zone_t *)zones[i];
        if (z->introspect && z->introspect->enumerator)
            z->introspect->enumerator(mach_task_self(), &c, MALLOC_PTR_IN_USE_RANGE_TYPE, zones[i], reader, tallied);
    }
    NSMutableString *r = [NSMutableString stringWithFormat:@"%zu %zu -\n", c.blocks, c.plain];
    for (int i = 0; i < n; i++)
        if (c.count[i]) [r appendFormat:@"%d %zu %s\n", c.count[i], c.bytes[i], class_getName(all[i])];
    free(all);
    free(c.count);
    free(c.bytes);
    return r;
}

// Where Safari uses SwiftUI: its hosting views in all windows, also hidden ones, by class.
static void islands(NSView *v, NSCountedSet *to) {
    NSString *n = NSStringFromClass([v class]);
    if ([n containsString:@"NSHosting"]) [to addObject:n];
    for (NSView *s in v.subviews)
        islands(s, to);
}

// Every round of the main loop that takes longer than 4 ms: "[loop] 12.3456 78.9 55.5" is when it began, on the clock
// that "clock" tells, how many ms it took, and how many of them the main thread had a processor.
static double began, worked;

static double processor(void) {
    thread_basic_info_data_t i;
    mach_msg_type_number_t n = THREAD_BASIC_INFO_COUNT;
    static thread_t me;
    if (!me) me = mach_thread_self();
    if (thread_info(me, THREAD_BASIC_INFO, (thread_info_t)&i, &n)) return 0;
    return i.user_time.seconds + i.system_time.seconds + (i.user_time.microseconds + i.system_time.microseconds) / 1e6;
}

static void rounds(void) {
    CFRunLoopObserverRef o = CFRunLoopObserverCreateWithHandler(
        NULL, kCFRunLoopBeforeWaiting | kCFRunLoopAfterWaiting, YES, 1 << 30,
        ^(CFRunLoopObserverRef o, CFRunLoopActivity a) {
            double t = CACurrentMediaTime();
            if (a == kCFRunLoopAfterWaiting) {
                began = t;
                worked = processor();
                return;
            }
            if (began && t - began > 0.004)
                fprintf(stderr, "[loop] %.4f %.1f %.1f\n", began, (t - began) * 1000, (processor() - worked) * 1000);
            began = 0;
        });
    CFRunLoopAddObserver(CFRunLoopGetMain(), o, kCFRunLoopCommonModes);
}

static NSString *choose(NSString *path) {
    NSMenu *m = [NSApp mainMenu];
    NSMenuItem *i = nil;
    for (NSString *t in [path componentsSeparatedByString:@"/"]) {
        if (i) m = i.submenu;
        if ([m respondsToSelector:sel_registerName("_updateWithoutSubmenus")])
            [m performSelector:sel_registerName("_updateWithoutSubmenus")];
        i = nil;
        for (NSMenuItem *x in m.itemArray) {
            if (is(x.title, t) && !x.hidden) {
                i = x;
                break;
            }
        }
        if (!i) return [@"no " stringByAppendingString:t];
    }
    if (!i.enabled) return @"off";
    SEL a = i.action;
    id to = i.target;
    dispatch_async(dispatch_get_main_queue(), ^{
        fprintf(stderr, "[do] %.4f %s\n", CACurrentMediaTime(), path.UTF8String);
        [NSApp sendAction:a to:to from:i];
    });
    return @"ok";
}

static NSString *answer(NSString *q) {
    // And how long this round is going on already
    if ([q isEqual:@"clock"]) {
        double t = CACurrentMediaTime();
        return [NSString stringWithFormat:@"%.4f %.4f", t, began ? t - began : 0];
    }
    if ([q hasPrefix:@"do "]) return choose([q substringFromIndex:3]);
    if ([q isEqual:@"islands"]) {
        NSCountedSet *c = [NSCountedSet set];
        for (NSWindow *w in [NSApp windows])
            islands(w.contentView.superview, c);
        NSMutableString *r = [NSMutableString string];
        for (NSString *n in c)
            [r appendFormat:@"%lu %@\n", (unsigned long)[c countForObject:n], n];
        return r.length ? r : @"none";
    }
    if ([q hasPrefix:@"class "]) { // what it can do and has: class WBSCompletionListIconHostingController
        Class c = NSClassFromString([q substringFromIndex:6]);
        if (!c) return @"no such class";
        NSMutableString *r =
            [NSMutableString stringWithFormat:@"%s: %s\n", class_getName(c), class_getName(class_getSuperclass(c))];
        unsigned n;
        for (int meta = 0; meta < 2; meta++) {
            Method *m = class_copyMethodList(meta ? object_getClass(c) : c, &n);
            for (unsigned i = 0; i < n; i++) {
                [r appendFormat:@"%c %s %s\n", meta ? '+' : '-', sel_getName(method_getName(m[i])),
                                method_getTypeEncoding(m[i])];
            }
            free(m);
        }
        Ivar *v = class_copyIvarList(c, &n);
        for (unsigned i = 0; i < n; i++) {
            [r appendFormat:@"%s %s %td\n", ivar_getName(v[i]) ?: "", ivar_getTypeEncoding(v[i]) ?: "",
                            ivar_getOffset(v[i])];
        }
        free(v);
        return r;
    }
    if ([q hasPrefix:@"where "]) return where([q substringFromIndex:6]);
    if ([q hasPrefix:@"value "]) return [[NSApp valueForKeyPath:[q substringFromIndex:6]] description] ?: @"nil";
    if ([q isEqual:@"objects"]) return objects();
    if ([q hasPrefix:@"default "])
        return [[[NSUserDefaults standardUserDefaults] objectForKey:[q substringFromIndex:8]] description] ?: @"nil";
    if ([q hasPrefix:@"tree"]) {
        NSUInteger at = q.length > 5 ? [q substringFromIndex:5].intValue : 0;
        NSWindow *w = at < windows().count ? windows()[at] : nil;
        fprintf(stderr, "[tree] %s “%s” %s\n", object_getClassName(w), w.title.UTF8String,
                NSStringFromRect(w.frame).UTF8String);
        tree(w.contentView.superview, 1);
        return @"ok";
    }
    if ([q hasPrefix:@"menu "]) { // the entries of a menu, named by its path: menu Develop/User Agent
        NSMenu *m = [NSApp mainMenu];
        for (NSString *t in [[q substringFromIndex:5] componentsSeparatedByString:@"/"])
            m = [[m itemWithTitle:t] submenu];
        if ([m respondsToSelector:sel_registerName("_updateWithoutSubmenus")])
            [m performSelector:sel_registerName("_updateWithoutSubmenus")];
        for (NSMenuItem *i in m.itemArray) {
            fprintf(stderr, "[tree] %s “%s” attributed “%s”%s%s%s%s view %s\n", object_getClassName(i),
                    i.title.UTF8String, i.attributedTitle.string.UTF8String, i.isSeparatorItem ? " line" : "",
                    i.hidden ? " hidden" : "", i.alternate ? " alternate" : "", i.enabled ? "" : " off",
                    object_getClassName(i.view));
        }
        return @"ok";
    }
    // The shown fields, with colour and grey text
    if ([q hasPrefix:@"texts"]) {
        for (NSWindow *w in windows())
            texts(w.contentView.superview);
        return @"ok";
    }
    if ([q hasPrefix:@"constraints "]) {
        int skip = 0;
        for (NSWindow *w in windows()) {
            NSView *v = find(w.contentView.superview, [q substringFromIndex:12], &skip);
            if (v) {
                return [NSString stringWithFormat:@"%@ fits %@\n%@\naround it %@", v, NSStringFromSize(v.fittingSize),
                                                  v.constraints, v.superview.constraints];
            }
        }
    }
    if ([q isEqual:@"tips"]) {
        for (NSWindow *w in windows()) {
            tips(w.contentView.superview);
            return @"ok";
        }
    }
    if ([q hasPrefix:@"js "]) {
        extern NSString *SOWPageScript(NSString *);
        return SOWPageScript([q substringFromIndex:3]);
    }
    if ([q hasPrefix:@"set "]) {
        NSArray *p = [[q substringFromIndex:4] componentsSeparatedByString:@"="];
        [NSApp setValue:@([p.lastObject doubleValue]) forKeyPath:p.firstObject];
        return @"ok";
    }
    // Of the first view with that class or text
    if ([q hasPrefix:@"layers "]) {
        int skip = 0;
        for (NSWindow *w in windows()) {
            NSView *v = find(w.contentView.superview, [q substringFromIndex:7], &skip);
            if (v) {
                layers(v.layer, 0);
                return @"ok";
            }
        }
    }
    return @"?";
}

__attribute__((constructor)) static void listen(void) {
    if (!getenv("SOW_UI") || getenv("SOW_SERVICE")) return;
    if (getenv("SOW_LOOP")) rounds();
    // SOW_UI=name: files of its own, for tests that run side by side
    const char *own = getenv("SOW_UI");
    NSString *box = strcmp(own, "1") ? [NSString stringWithFormat:@"-%s", own] : @"",
             *ask = [[@"/private/tmp/sow-ask" stringByAppendingString:box] retain],
             *say = [[@"/private/tmp/sow-answer" stringByAppendingString:box] retain];
    // The main thread is what is measured: it isn't kept from its work by looking for the file
    [NSThread detachNewThreadWithBlock:^{
        for (;; usleep(20000)) {
            @autoreleasepool {
                NSString *q = access(ask.UTF8String, R_OK)
                                  ? nil
                                  : [NSString stringWithContentsOfFile:ask encoding:NSUTF8StringEncoding error:nil];
                if (!q.length) continue;
                unlink(ask.UTF8String);
                CFRunLoopPerformBlock(
                    CFRunLoopGetMain(), (CFArrayRef) @[ (id)kCFRunLoopCommonModes, NSEventTrackingRunLoopMode ], ^{
                        NSString *a = nil;
                        @try {
                            a = answer(
                                [q stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]);
                        } @catch (id e) {
                            a = [e description];
                        }
                        [a writeToFile:say atomically:YES encoding:NSUTF8StringEncoding error:nil];
                    });
                CFRunLoopWakeUp(CFRunLoopGetMain());
            }
        }
    }];
}
