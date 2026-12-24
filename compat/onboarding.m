// Apple's welcome sheets (OnBoardingKit): a symbol, a title, a text, the program's own part and up to two buttons.
// Darling's have nothing in them. Safari asks with one before it tries Adaptive Dark Mode.
#import "sow.h"

@interface SOWTemplate : NSObject {
@public
    NSString *title, *text, *symbol;
    NSView *content, *top;
}
@end

@implementation SOWTemplate

- (void)dealloc {
    [title release];
    [text release];
    [symbol release];
    [content release];
    [top release];
    [super dealloc];
}

@end

@interface SOWWelcome : NSObject {
@public
    NSView *template;
    NSArray *names;
    NSButton *first, *second, *link;
}
@end

@implementation SOWWelcome

- (void)dealloc {
    [template release];
    [names release];
    [first release];
    [second release];
    [link release];
    [super dealloc];
}

@end
static char partsKey;

static SOWTemplate *parts(id v) { return objc_getAssociatedObject(v, &partsKey); }

static SOWWelcome *held(id v) { return objc_getAssociatedObject(v, &partsKey); }

static NSTextField *label(NSString *t, CGFloat size, NSFontWeight weight, NSColor *color) {
    NSTextField *f = [NSTextField wrappingLabelWithString:t ?: @""];
    f.font = [NSFont systemFontOfSize:size weight:weight];
    f.alignment = NSTextAlignmentCenter;
    f.textColor = color;
    f.selectable = NO;
    f.preferredMaxLayoutWidth = 380;
    f.translatesAutoresizingMaskIntoConstraints = NO;
    return f;
}

static id template(NSView *self, SEL s, NSString *title, NSString *text, id symbol, NSInteger style) {
    if (!(self = [self initWithFrame:NSMakeRect(0, 0, 480, 400)])) return nil;
    SOWTemplate *p = [[SOWTemplate new] autorelease];
    p->title = [title copy];
    p->text = [text copy];
    p->symbol = [symbol retain];
    objc_setAssociatedObject(self, &partsKey, p, OBJC_ASSOCIATION_RETAIN);
    NSImage *i = [symbol isKindOfClass:[NSImage class]] ? symbol
                 : [symbol isKindOfClass:[NSString class]]
                     ? [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil]
                     : nil;
    NSImageView *image = [[NSImageView new] autorelease];
    image.image = i;
    image.contentTintColor = [NSColor controlAccentColor];
    image.imageScaling = NSImageScaleProportionallyUpOrDown;
    image.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField *a = label(title, 22, NSFontWeightBold, [NSColor labelColor]),
                *b = label(text, 13, NSFontWeightRegular, [NSColor secondaryLabelColor]);
    NSView *c = p->content = [NSView new];
    c.translatesAutoresizingMaskIntoConstraints = NO;
    NSView *top = p->top = [NSView new];
    top.translatesAutoresizingMaskIntoConstraints = NO;
    NSLayoutConstraint *flat = [top.heightAnchor constraintEqualToConstant:0];
    flat.priority = 1;
    for (NSView *v in @[ top, image, a, b, c ])
        [self addSubview:v];
    [NSLayoutConstraint activateConstraints:@[
        [top.topAnchor constraintEqualToAnchor:self.topAnchor],
        [top.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [top.trailingAnchor constraintEqualToAnchor:self.trailingAnchor], flat,
        [image.topAnchor constraintEqualToAnchor:top.bottomAnchor constant:i ? 28 : 0],
        [image.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [image.widthAnchor constraintEqualToConstant:52], [image.heightAnchor constraintEqualToConstant:i ? 52 : 0],
        [a.topAnchor constraintEqualToAnchor:image.bottomAnchor constant:14],
        [a.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:50],
        [a.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-50],
        [b.topAnchor constraintEqualToAnchor:a.bottomAnchor constant:8],
        [b.leadingAnchor constraintEqualToAnchor:a.leadingAnchor],
        [b.trailingAnchor constraintEqualToAnchor:a.trailingAnchor],
        [c.topAnchor constraintEqualToAnchor:b.bottomAnchor constant:22],
        [c.leadingAnchor constraintEqualToAnchor:a.leadingAnchor],
        [c.trailingAnchor constraintEqualToAnchor:a.trailingAnchor],
        [c.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-10],
        [self.widthAnchor constraintEqualToConstant:480]
    ]];
    return self;
}

static id content(id self, SEL s) { return parts(self)->content; }

// The program's own part takes the whole place
static void fill(NSView *in, NSView *v) {
    for (NSView *o in [[in.subviews copy] autorelease])
        [o removeFromSuperview];
    if (![v isKindOfClass:[NSView class]]) return;
    v.translatesAutoresizingMaskIntoConstraints = NO;
    [in addSubview:v];
    [NSLayoutConstraint activateConstraints:@[
        [v.topAnchor constraintEqualToAnchor:in.topAnchor], [v.leadingAnchor constraintEqualToAnchor:in.leadingAnchor],
        [v.trailingAnchor constraintEqualToAnchor:in.trailingAnchor],
        [v.bottomAnchor constraintEqualToAnchor:in.bottomAnchor]
    ]];
}

// The sheet about dark pages has a picture on top and what to expect below, both made with SwiftUI, and the second
// one ends the program here. So: the same, made plainly.
static id dark(id v, BOOL top) {
    Class sheet = objc_getClass("AutoDarkModeSheetController");
    NSBundle *b = [NSBundle bundleForClass:sheet];
    if (top) { // its picture comes out black, so the symbol of the same thing
        if (!strstr(object_getClassName(v), "7AnyView")) return v;
        NSImageView *i =
            [NSImageView imageViewWithImage:[NSImage imageWithSystemSymbolName:@"appearance.darkmode.inverse"
                                                      accessibilityDescription:nil]];
        i.contentTintColor = [NSColor controlAccentColor];
        i.imageScaling = NSImageScaleProportionallyUpOrDown;
        NSView *all = [[NSView new] autorelease];
        i.translatesAutoresizingMaskIntoConstraints = NO;
        [all addSubview:i];
        [NSLayoutConstraint activateConstraints:@[
            [i.topAnchor constraintEqualToAnchor:all.topAnchor constant:64],
            [i.bottomAnchor constraintEqualToAnchor:all.bottomAnchor constant:-36],
            [i.centerXAnchor constraintEqualToAnchor:all.centerXAnchor], [i.widthAnchor constraintEqualToConstant:120],
            [i.heightAnchor constraintEqualToConstant:120]
        ]];
        return all;
    }
    if (!v || !strstr(object_getClassName(v), "AutoDarkModeOnboardingDisclaimer")) return v;
    NSView *all = [[NSView new] autorelease];
    NSView *above = nil;
    NSArray *rows = @[
        @[ @"circle.righthalf.filled", @"Elements may have lower contrast" ],
        @[ @"paintpalette.fill", @"Colors may appear different" ],
        @[ @"exclamationmark.triangle.fill", @"Some websites are unsupported" ]
    ];
    for (NSArray *r in rows) {
        NSImageView *i = [NSImageView imageViewWithImage:[NSImage imageWithSystemSymbolName:r[0]
                                                                   accessibilityDescription:nil]];
        i.contentTintColor = [NSColor controlAccentColor];
        NSTextField *t = [NSTextField labelWithString:[b localizedStringForKey:r[1] value:r[1] table:nil]];
        t.font = [NSFont systemFontOfSize:13];
        for (NSView *x in @[ i, t ]) {
            x.translatesAutoresizingMaskIntoConstraints = NO;
            [all addSubview:x];
        }
        [NSLayoutConstraint activateConstraints:@[
            [i.leadingAnchor constraintEqualToAnchor:all.leadingAnchor constant:60],
            [i.widthAnchor constraintEqualToConstant:22], [i.heightAnchor constraintEqualToConstant:22],
            [i.topAnchor constraintEqualToAnchor:above ? above.bottomAnchor : all.topAnchor constant:above ? 12 : 0],
            [t.leadingAnchor constraintEqualToAnchor:i.trailingAnchor constant:12],
            [t.centerYAnchor constraintEqualToAnchor:i.centerYAnchor],
            [t.trailingAnchor constraintLessThanOrEqualToAnchor:all.trailingAnchor]
        ]];
        above = i;
    }
    [above.bottomAnchor constraintEqualToAnchor:all.bottomAnchor].active = YES;
    return all;
}

static void setArea(id self, SEL s, id v) { fill(parts(self)->content, dark(v, NO)); }

static void setTop(id self, SEL s, id v) { fill(parts(self)->top, v ? dark(v, YES) : nil); }

static void setEnabled(id self, SEL s, BOOL on) {
    SOWWelcome *c = held(self);
    c->first.enabled = c->second.enabled = c->link.enabled = on;
}

static id container(NSViewController *self, SEL s, NSView *v, NSString *one, NSString *two, NSString *link) {
    if (!(self = [self initWithNibName:nil bundle:nil])) return nil;
    SOWWelcome *c = [[SOWWelcome new] autorelease];
    c->template = [v retain];
    objc_setAssociatedObject(self, &partsKey, c, OBJC_ASSOCIATION_RETAIN);
    NSButton *made[3] = {0};
    NSString *names[3] = {one, two, link};
    for (int i = 0; i < 3; i++) {
        if (names[i].length) {
            NSButton *b = made[i] = [[NSButton buttonWithTitle:names[i] target:nil action:NULL] retain];
            b.translatesAutoresizingMaskIntoConstraints = NO;
            b.controlSize = NSControlSizeLarge;
            if (!i) b.keyEquivalent = @"\r";
            if (i == 1) b.keyEquivalent = @"\033";
            if (i == 2) b.bordered = NO;
        }
    }
    c->first = made[0];
    c->second = made[1];
    c->link = made[2];
    return self;
}

static void load(NSViewController *self, SEL s) {
    SOWWelcome *c = held(self);
    NSView *v = [[[NSView alloc] initWithFrame:NSMakeRect(0, 0, 480, 480)] autorelease], *t = c ? c->template : nil;
    self.view = v;
    if (!t) return;
    t.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:t];
    NSMutableArray *all = [NSMutableArray arrayWithArray:@[
        [t.topAnchor constraintEqualToAnchor:v.topAnchor], [t.leadingAnchor constraintEqualToAnchor:v.leadingAnchor],
        [t.trailingAnchor constraintEqualToAnchor:v.trailingAnchor]
    ]];
    NSLayoutYAxisAnchor *under = t.bottomAnchor;
    NSButton *row[2] = {c->second, c->first};
    int n = !!c->first + !!c->second;
    NSButton *last = nil;
    if (c->link) {
        [v addSubview:c->link];
        [all addObjectsFromArray:@[
            [c->link.topAnchor constraintEqualToAnchor:under constant:6],
            [c->link.centerXAnchor constraintEqualToAnchor:v.centerXAnchor]
        ]];
        under = c->link.bottomAnchor;
    }
    for (int i = 0; i < 2; i++) {
        if (row[i]) {
            NSButton *b = row[i];
            [v addSubview:b];
            [all addObjectsFromArray:@[
                [b.topAnchor constraintEqualToAnchor:under constant:16], [b.heightAnchor constraintEqualToConstant:32],
                [b.bottomAnchor constraintEqualToAnchor:v.bottomAnchor constant:-24],
                [b.widthAnchor constraintEqualToConstant:n == 2 ? 180 : 200]
            ]];
            [all addObject:n == 1 ? [b.centerXAnchor constraintEqualToAnchor:v.centerXAnchor]
                           : last ? [b.leadingAnchor constraintEqualToAnchor:last.trailingAnchor constant:12]
                                  : [b.trailingAnchor constraintEqualToAnchor:v.centerXAnchor constant:-6]];
            last = b;
        }
    }
    if (!n) [all addObject:[under constraintEqualToAnchor:v.bottomAnchor constant:-20]];
    [NSLayoutConstraint activateConstraints:all];
    [v layoutSubtreeIfNeeded];
    [v setFrameSize:v.fittingSize];
    self.preferredContentSize = v.frame.size;
}

static id first(id self, SEL s) { return held(self)->first; }

static id second(id self, SEL s) { return held(self)->second; }

static id third(id self, SEL s) { return held(self)->link; }

static id shown(id self, SEL s) { return held(self)->template; }

__attribute__((constructor)) static void install(void) {
    Class v = objc_getClass("OBTemplateView"), c = objc_getClass("OBTemplateContainerViewController");
    if (!v || !c || ![v isSubclassOfClass:[NSView class]] || ![c isSubclassOfClass:[NSViewController class]] ||
        class_getInstanceMethod(v, sel_registerName("initWithTitle:bodyText:symbol:contentLayoutStyle:")))
        return;
    class_addMethod(v, sel_registerName("initWithTitle:bodyText:symbol:contentLayoutStyle:"), (IMP) template,
                    "@@:@@@q");
    class_addMethod(v, sel_registerName("contentView"), (IMP)content, "@@:");
    class_addMethod(v, sel_registerName("setContentArea:"), (IMP)setArea, "v@:@");
    class_addMethod(v, sel_registerName("setTopContent:"), (IMP)setTop, "v@:@");
    class_addMethod(c, sel_registerName("setControlsEnabled:"), (IMP)setEnabled, "v@:c");
    class_addMethod(c, sel_registerName("initWithTemplateView:firstButtonTitle:secondButtonTitle:linkButtonTitle:"),
                    (IMP)container, "@@:@@@@");
    class_replaceMethod(c, @selector(loadView), (IMP)load, "v@:");
    class_addMethod(c, sel_registerName("firstButton"), (IMP)first, "@@:");
    class_addMethod(c, sel_registerName("secondButton"), (IMP)second, "@@:");
    class_addMethod(c, sel_registerName("linkButton"), (IMP)third, "@@:");
    class_addMethod(c, sel_registerName("templateView"), (IMP)shown, "@@:");
}
