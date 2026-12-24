// Debug aid: SOW_DUMP=PreferencesUIController,GeneralPreferences lists what those classes declare. A name ending in *
// lists every class that starts with it or inherits from it.
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

static void methods(Class c, char kind) {
    unsigned n;
    Method *m = class_copyMethodList(c, &n);
    for (unsigned i = 0; i < n; i++) {
        fprintf(stderr, "[dump]   %c%s  %s\n", kind, sel_getName(method_getName(m[i])),
                method_getTypeEncoding(m[i]) ?: "");
    }
    free(m);
}

static void dump(Class c) {
    Class s = class_getSuperclass(c);
    unsigned n;
    fprintf(stderr, "[dump] @interface %s : %s (%zu bytes)\n", class_getName(c), s ? class_getName(s) : "-",
            class_getInstanceSize(c));
    Ivar *v = class_copyIvarList(c, &n);
    for (unsigned i = 0; i < n; i++) {
        fprintf(stderr, "[dump]   %s %s @%td\n", ivar_getTypeEncoding(v[i]) ?: "", ivar_getName(v[i]) ?: "",
                ivar_getOffset(v[i]));
    }
    free(v);
    methods(object_getClass((id)c), '+');
    methods(c, '-');
}

__attribute__((constructor)) static void SOWDump(void) {
    const char *spec = getenv("SOW_DUMP");
    if (!spec || getenv("SOW_SERVICE")) return;
    for (NSString *name in [@(spec) componentsSeparatedByString:@","]) {
        if (![name hasSuffix:@"*"]) {
            Class c = objc_getClass(name.UTF8String);
            if (c)
                dump(c);
            else
                fprintf(stderr, "[dump] no class %s\n", name.UTF8String);
            continue;
        }
        name = [name substringToIndex:name.length - 1];
        unsigned n;
        Class *all = objc_copyClassList(&n), base = objc_getClass(name.UTF8String);
        for (unsigned i = 0; i < n; i++) {
            BOOL match = !strncmp(class_getName(all[i]), name.UTF8String, name.length);
            for (Class s = class_getSuperclass(all[i]); base && s && !match; s = class_getSuperclass(s))
                match = s == base;
            if (match) dump(all[i]);
        }
        free(all);
    }
}

// SOW_DUMP=@toolbars: some seconds after launch, what each toolbar item's view asks for.
static void dumpView(NSView *v, int depth) {
    static int limit;
    if (!limit) limit = atoi(getenv("SOW_DEPTH") ?: "5");
    if (depth > limit) return;
    NSLog(@"[view] %*s%@ %@ intrinsic %@ hug %g resist %g tamic %d%s", depth * 2, "", [v class],
          NSStringFromRect(v.frame), NSStringFromSize(v.intrinsicContentSize),
          [v contentHuggingPriorityForOrientation:0], [v contentCompressionResistancePriorityForOrientation:0],
          v.translatesAutoresizingMaskIntoConstraints, v.hidden ? " hidden" : "");
    CALayer *l = v.layer;
    if (l) {
        NSLog(@"[view] %*s* %@ %@ contents %d masks %d mask %@ opacity %g hidden %d in %@", depth * 2, "", [l class],
              NSStringFromRect(l.frame), !!l.contents, l.masksToBounds, l.mask, l.opacity, l.hidden,
              [l.superlayer.delegate class]);
    }
    if ([v isKindOfClass:[NSButton class]]) {
        NSLog(@"[view] %*s\" %@ image %@ action %s position %d of %@ cell %@ %@", depth * 2, "", [(id)v title],
              [(id)v image], sel_getName([(id)v action]), (int)[(NSButton *)v imagePosition], [[(id)v cell] class],
              NSStringFromSize([[(id)v cell] cellSize]), [[(id)v cell] image]);
    }
    if ([v isKindOfClass:[NSScrollView class]]) {
        NSEdgeInsets i = [(NSScrollView *)v contentInsets], a = [v safeAreaInsets];
        NSLog(@"[view] %*s\" adjusts %d insets top %g left %g safe area top %g left %g scrolled to %@", depth * 2, "",
              [(NSScrollView *)v automaticallyAdjustsContentInsets], i.top, i.left, a.top, a.left,
              NSStringFromRect([(NSScrollView *)v contentView].bounds));
    }
    if ([v isKindOfClass:[NSTableView class]]) {
        NSLog(@"[view] %*s\" rows %ld height %g size style %ld automatic %d highlight %ld spacing %@ style %ld",
              depth * 2, "", (long)[(NSTableView *)v numberOfRows], [(NSTableView *)v rowHeight],
              (long)[(NSTableView *)v rowSizeStyle], [(NSTableView *)v usesAutomaticRowHeights],
              (long)[(NSTableView *)v selectionHighlightStyle], NSStringFromSize([(NSTableView *)v intercellSpacing]),
              [v respondsToSelector:@selector(style)] ? (long)[(NSTableView *)v style] : -1);
    }
    if ([v isKindOfClass:objc_getClass("NSGlassEffectView")]) {
        NSLog(@"[view] %*s\" glass radius %g tint %@", depth * 2, "", [(NSGlassEffectView *)v cornerRadius],
              [(NSGlassEffectView *)v tintColor]);
    }
    if ([v isKindOfClass:[NSTextField class]]) NSLog(@"[view] %*s\" %@", depth * 2, "", [(id)v attributedStringValue]);
    for (NSLayoutConstraint *c in v.constraints)
        NSLog(@"[view] %*s| %@", depth * 2, "", c);
    for (NSView *s in v.subviews)
        dumpView(s, depth + 1);
}

__attribute__((constructor)) static void dumpToolbars(void) {
    char *e = getenv("SOW_DUMP");
    if (!e || strcmp(e, "@toolbars")) return;
    dispatch_after(dispatch_time(0, atoi(getenv("SOW_AFTER") ?: "22") * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        for (NSWindow *w in [NSApp windows]) {
            for (NSToolbarItem *i in w.toolbar.items) {
                NSLog(@"[view] ITEM %@ (%@) min %@ max %@ hidden %d", i.itemIdentifier, [i class],
                      NSStringFromSize(i.minSize), NSStringFromSize(i.maxSize), [(id)i isHidden]);
                if (i.view) dumpView(i.view, 1);
            }
        }
        if (getenv("SOW_DEPTH")) {
            for (NSWindow *w in [NSApp windows]) {
                if (w.visible) {
                    NSLog(@"[view] WINDOW %@ mask %lx accessories %@", w, (long)w.styleMask,
                          w.titlebarAccessoryViewControllers);
                    for (id c in w.titlebarAccessoryViewControllers)
                        dumpView([c view], 1);
                    dumpView(w.contentView.superview, 0);
                }
            }
        }
    });
}

// Which stored properties of an object, or of the objects it holds, name this view.
static void holders(id o, id view, int deep, NSString *path) {
    for (Class c = o ? object_getClass(o) : Nil; c && strncmp(class_getName(c), "NSObject", 9);
         c = class_getSuperclass(c)) {
        unsigned n = 0;
        Ivar *list = class_copyIvarList(c, &n);
        for (unsigned i = 0; i < n; i++) {
            const char *t = ivar_getTypeEncoding(list[i]);
            if (!t || t[0] != '@' || t[1] == '?') continue;
            id v = *(id *)((char *)o + ivar_getOffset(list[i]));
            NSString *p = [path stringByAppendingFormat:@".%s", ivar_getName(list[i])];
            if (v == view)
                NSLog(@"[event]   held by %@", p);
            else if (v && deep && !strncmp(t, "@\"", 2) &&
                     [p rangeOfString:@"ontroller" options:0 range:NSMakeRange(path.length, p.length - path.length)]
                         .length)
                holders(v, view, deep - 1, p);
        }
        free(list);
    }
}

// SOW_DUMP=@events: which window and first responder get each click and key, and each change of first responder.
static void (*oldSend)(NSWindow *, SEL, NSEvent *);
static BOOL (*oldFirst)(NSWindow *, SEL, id);

static void sendEvent(NSWindow *self, SEL s, NSEvent *e) {
    BOOL key = e.type == NSEventTypeKeyDown, down = e.type == NSEventTypeLeftMouseDown;
    if (key || down) {
        NSLog(@"[event] %s %@ window %@ first %@ key %d hit %@", key ? "key" : "click",
              key ? e.characters : NSStringFromPoint(e.locationInWindow), self.title, [self.firstResponder class],
              self.keyWindow,
              key ? nil
                  : [[self.contentView.superview hitTest:[self.contentView.superview convertPoint:e.locationInWindow
                                                                                         fromView:nil]] class]);
    }
    if (down) {
        for (NSView *v = [self.contentView.superview hitTest:[self.contentView.superview convertPoint:e.locationInWindow
                                                                                             fromView:nil]];
             v; v = v.superview) {
            NSLog(@"[event]   in %@ %@ editable %d selectable %d enabled %d", [v class], NSStringFromRect(v.frame),
                  [v respondsToSelector:@selector(isEditable)] && [(id)v isEditable],
                  [v respondsToSelector:@selector(isSelectable)] && [(id)v isSelectable],
                  [v respondsToSelector:@selector(isEnabled)] && [(id)v isEnabled]);
        }
    }
    if (down) {
        NSView *hit = [self.contentView.superview hitTest:e.locationInWindow];
        if ([hit class] == [NSView class]) {
            holders(self.windowController, hit, 2, @"window controller");
            for (NSResponder *r = hit; r; r = r.nextResponder)
                if ([r isKindOfClass:[NSViewController class]]) holders(r, hit, 1, NSStringFromClass([r class]));
        }
    }
    oldSend(self, s, e);
}

static BOOL first(NSWindow *self, SEL s, id r) {
    BOOL ok = oldFirst(self, s, r);
    NSLog(@"[event] first responder %@ -> %d, now %@", [r class], ok, [self.firstResponder class]);
    return ok;
}

static void (*oldAction)(NSControl *, SEL, SEL), (*oldTarget)(NSControl *, SEL, id), (*oldCell)(NSControl *, SEL, id);
#define FIELD(self) !strncmp(object_getClassName(self), "Unified", 7)

static void action(NSControl *self, SEL s, SEL v) {
    oldAction(self, s, v);
    if (FIELD(self)) {
        NSLog(@"[event] %@ action %s now %s %@", [self class], sel_getName(v), sel_getName(self.action),
              [NSThread callStackSymbols]);
    }
}

static void target(NSControl *self, SEL s, id v) {
    oldTarget(self, s, v);
    if (FIELD(self)) NSLog(@"[event] %@ target %@ now %@", [self class], v, self.target);
}

static void cell(NSControl *self, SEL s, id v) {
    oldCell(self, s, v);
    if (FIELD(self)) NSLog(@"[event] %@ %p cell %@ %@", [self class], self, [v class], [NSThread callStackSymbols]);
}

__attribute__((constructor)) static void dumpEvents(void) {
    char *e = getenv("SOW_DUMP");
    if (!e || strcmp(e, "@events")) return;
    oldAction = (void *)method_setImplementation(class_getInstanceMethod([NSControl class], @selector(setAction:)),
                                                 (IMP)action);
    oldTarget = (void *)method_setImplementation(class_getInstanceMethod([NSControl class], @selector(setTarget:)),
                                                 (IMP)target);
    oldCell =
        (void *)method_setImplementation(class_getInstanceMethod([NSControl class], @selector(setCell:)), (IMP)cell);
    dispatch_async(dispatch_get_main_queue(), ^{
        oldSend = (void *)method_setImplementation(class_getInstanceMethod([NSWindow class], @selector(sendEvent:)),
                                                   (IMP)sendEvent);
        oldFirst = (void *)method_setImplementation(
            class_getInstanceMethod([NSWindow class], @selector(makeFirstResponder:)), (IMP)first);
    });
}
