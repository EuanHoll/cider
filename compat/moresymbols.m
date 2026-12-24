// System symbols that neither symbols.m nor Darling has a drawing for, and two of AppKit's named pictures.
#import "sow.h"

@interface NSObject (SVG)
- (id)initWithPointSize:(NSSize)size scale:(CGFloat)scale symbolGlyphMode:(BOOL)filled;
@end

static const struct {
    const char *name;
    BOOL filled;
    const char *path;
} kSymbols[] = {

#include "moresymbols.inc"
};

static int find(NSString *name) {
    const char *s = name.UTF8String;
    for (int i = 0; s && i < (int)(sizeof kSymbols / sizeof *kSymbols); i++)
        if (!strcmp(kSymbols[i].name, s)) return i;
    return -1;
}

// AppKit's reader of SVG pictures, for paths on a grid of 24 by 24.
// Read once for each size: a symbol is drawn many times
static NSImageRep *render(NSString *paths, NSSize size) {
    static NSCache *all;
    if (!all) all = [NSCache new];
    NSString *key = [NSString stringWithFormat:@"%g %g %@", size.width, size.height, paths];
    NSImageRep *had = [all objectForKey:key];
    if (had) return had;
    NSString *svg = [NSString
        stringWithFormat:
            @"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"24\" height=\"24\" viewBox=\"0 0 24 24\">%@</svg>",
            paths];
    id reader = [[[objc_getClass("_NSSVGParserDelegate") alloc] initWithPointSize:size scale:2
                                                                  symbolGlyphMode:NO] autorelease];
    NSXMLParser *parser = [[[NSXMLParser alloc] initWithData:[svg dataUsingEncoding:NSUTF8StringEncoding]] autorelease];
    parser.delegate = reader;
    if (!reader || ![parser parse]) return nil;
    had = [[object_getIvar(reader, class_getInstanceVariable([reader class], "_rep")) retain] autorelease];
    if (had) [all setObject:had forKey:key];
    return had;
}

static NSString *path(int i) {
    NSString *look =
        kSymbols[i].filled
            ? @"fill=\"#000\""
            : @"fill=\"none\" stroke=\"#000\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"";
    return [NSString stringWithFormat:@"<path %@ d=\"%s\"/>", look, kSymbols[i].path];
}

static char nameKey;
static id (*old_symbol)(id, SEL, NSString *, NSString *, id);

static id symbol(id self, SEL s, NSString *name, NSString *description, id configuration) {
    int i = find(name);
    id image = i < 0 ? old_symbol(self, s, name, description, configuration) : nil;
    if (i < 0) {
        if (!image && getenv("SOW_LOG")) NSLog(@"no symbol %@", name);
        return image;
    }
    // A symbol AppKit does have gives the size and the other properties.
    image = old_symbol(self, s, @"star", description, configuration);
    objc_setAssociatedObject(image, &nameKey, name, OBJC_ASSOCIATION_COPY);
    for (NSImageRep *r in [[[image representations] copy] autorelease])
        [image removeRepresentation:r];
    [image addRepresentation:[[[NSCustomImageRep alloc] initWithSize:[image size]
                                                             flipped:NO
                                                      drawingHandler:^BOOL(NSRect r) {
                                                          return [render(path(i), r.size) drawInRect:r];
                                                      }] autorelease]];
    return image;
}

static id (*old_configured)(NSImage *, SEL, id); // makes the picture anew, of the symbol AppKit has

static id configured(NSImage *self, SEL s, id configuration) {
    NSString *name = objc_getAssociatedObject(self, &nameKey);
    return name ? symbol([NSImage class], sel_registerName("_systemSymbolImageNamed:description:configuration:"), name,
                         self.accessibilityDescription, configuration)
                : old_configured(self, s, configuration);
}

static id (*old_named)(id, SEL, NSString *);

static id named(id self, SEL s, NSString *name) {
    id image = old_named(self, s, name);
    if (image || !name) return image;
    NSString *paths = nil;
    NSSize size = {32, 32};
    if ([name isEqualToString:@"NSCaution"]) {
        paths = @"<path fill=\"#ffcc00\" stroke=\"#ffcc00\" stroke-width=\"2\" stroke-linejoin=\"round\" d=\"M12 3L22 "
                @"21H2z\"/><path fill=\"none\" stroke=\"#000\" stroke-width=\"2\" stroke-linecap=\"round\" d=\"M12 "
                @"9v5M12 17.5v.01\"/>";
    }
    if ([name isEqualToString:@"NSToolbarBookmarks"])
        return [self imageWithSystemSymbolName:@"book" accessibilityDescription:nil];
    if (!paths) return nil;
    image = [[[NSImage alloc] initWithSize:size] autorelease];
    [image addRepresentation:render(paths, size)];
    [image setName:name];
    return image;
}

__attribute__((constructor)) static void install(void) {
    Method m =
        class_getClassMethod([NSImage class], sel_registerName("_systemSymbolImageNamed:description:configuration:"));
    if (m) *(IMP *)&old_symbol = method_setImplementation(m, (IMP)symbol);
    m = class_getInstanceMethod([NSImage class], @selector(imageWithSymbolConfiguration:));
    if (m) *(IMP *)&old_configured = method_setImplementation(m, (IMP)configured);
    m = class_getClassMethod([NSImage class], @selector(imageNamed:));
    if (m) *(IMP *)&old_named = method_setImplementation(m, (IMP)named);
}
