// Safari keeps the icon of every site as a Windows .ico file with a few sizes in it. Darling reads those but cannot write them, so no site had an icon.
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>

@interface SOWIcon : NSObject { @public CFMutableDataRef out; NSMutableArray *images; } @end
@implementation SOWIcon
- (void)dealloc { CFRelease(out); [images release]; [super dealloc]; }
@end
static char key;
static SOWIcon *iconOf(CGImageDestinationRef d) { return d ? objc_getAssociatedObject((id)d, &key) : nil; }

static CGImageDestinationRef create(CFMutableDataRef data, CFStringRef type, size_t count, CFDictionaryRef options) {
    CGImageDestinationRef d = CGImageDestinationCreateWithData(data, type, count, options);
    if (d && data && type && CFEqual(type, CFSTR("com.microsoft.ico"))) { SOWIcon *i = [SOWIcon new]; i->out = (void *)CFRetain(data); i->images = [NSMutableArray new]; objc_setAssociatedObject((id)d, &key, i, OBJC_ASSOCIATION_RETAIN); [i release]; }
    return d;
}
static void add(CGImageDestinationRef d, CGImageRef image, CFDictionaryRef properties) {
    SOWIcon *i = iconOf(d); if (!i) CGImageDestinationAddImage(d, image, properties); else if (image) [i->images addObject:(id)image];
}
// Six bytes, sixteen for each image, then the images. A PNG as it is counts as one.
static bool finalize(CGImageDestinationRef d) {
    SOWIcon *i = iconOf(d); if (!i) return CGImageDestinationFinalize(d);
    NSUInteger n = i->images.count; if (!n || n > 255) return false; uint32_t at = 6 + 16 * n; NSMutableData *all = [NSMutableData data]; CFDataAppendBytes(i->out, (UInt8[]) { 0, 0, 1, 0, n, 0 }, 6);
    for (id image in i->images) {
        size_t w = CGImageGetWidth((CGImageRef)image), h = CGImageGetHeight((CGImageRef)image); if (w > 256 || h > 256) return false;
        NSMutableData *png = [NSMutableData data]; CGImageDestinationRef p = CGImageDestinationCreateWithData((CFMutableDataRef)png, CFSTR("public.png"), 1, NULL); if (!p) return false;
        CGImageDestinationAddImage(p, (CGImageRef)image, NULL); bool ok = CGImageDestinationFinalize(p); CFRelease(p); if (!ok || !png.length) return false;
        struct __attribute__((packed)) { uint8_t w, h, colours, zero; uint16_t planes, bits; uint32_t size, at; } entry = { w, h, 0, 0, 1, 32, png.length, at };  // 256 is written as 0
        CFDataAppendBytes(i->out, (void *)&entry, sizeof entry); [all appendData:png]; at += png.length;
    }
    CFDataAppendBytes(i->out, all.bytes, all.length); return true;
}
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *n, *o; } iCreate = { (void *)create, (void *)CGImageDestinationCreateWithData }, iAdd = { (void *)add, (void *)CGImageDestinationAddImage }, iFinalize = { (void *)finalize, (void *)CGImageDestinationFinalize };
