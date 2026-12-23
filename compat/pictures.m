// Pictures Darling's ImageIO cannot read: WebP, AVIF, animated GIF and PNG, icons and the odd kinds of BMP. ImageIO asks Onyx2D for a source for
// what it does not know itself; that question is answered here first, with the decoders of codecs/ (scripts/build-codecs.sh).
#import "sow.h"
#import <ImageIO/ImageIO.h>
#include <dlfcn.h>
#include "../codecs/pictures.h"

@interface O2DataProvider : NSObject @end
@interface O2ImageSource : NSObject { O2DataProvider *_provider; NSDictionary *_options; }
- (id)initWithDataProvider:(O2DataProvider *)p options:(NSDictionary *)o;
@end
extern CFDataRef O2DataProviderCopyData(O2DataProvider *);

static __typeof__(sow_open) *openPicture; static __typeof__(sow_info) *pictureInfo; static __typeof__(sow_frame) *pictureFrame; static __typeof__(sow_decode) *decodePicture; static __typeof__(sow_close) *closePicture;
static BOOL codecs(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *l = dlopen("/usr/local/lib/libsow_codecs.dylib", RTLD_LAZY); if (!l) { NSLog(@"no picture decoders: %s", dlerror()); return; }
        pictureInfo = dlsym(l, "sow_info"); pictureFrame = dlsym(l, "sow_frame"); decodePicture = dlsym(l, "sow_decode"); closePicture = dlsym(l, "sow_close"); openPicture = dlsym(l, "sow_open");
    });
    return openPicture != NULL;
}

// A plain PNG, for frames and icons that are one. Darling's decoder gives R, G, B, A.
static uint32_t *readPNG(const uint8_t *data, size_t length, int *width, int *height) {
    CFDataRef d = CFDataCreateWithBytesNoCopy(NULL, data, length, kCFAllocatorNull); CGImageSourceRef s = CGImageSourceCreateWithData(d, NULL);
    CGImageRef image = s ? CGImageSourceCreateImageAtIndex(s, 0, NULL) : NULL; CFDataRef pixels = image ? CGDataProviderCopyData(CGImageGetDataProvider(image)) : NULL;
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image), row = CGImageGetBytesPerRow(image); uint32_t *out = NULL;
    if (pixels && CGImageGetBitsPerPixel(image) == 32 && CFDataGetLength(pixels) >= row * h && (out = malloc(w * h * 4))) {
        BOOL opaque = CGImageGetAlphaInfo(image) == kCGImageAlphaNoneSkipLast; *width = w; *height = h;
        for (size_t y = 0; y < h; y++) {
            const uint32_t *from = (const void *)(CFDataGetBytePtr(pixels) + y * row); uint32_t *to = out + y * w;
            for (size_t x = 0; x < w; x++) { uint32_t v = from[x]; to[x] = (v & 0xff00ff00) | (v & 0xff) << 16 | (v >> 16 & 0xff) | (opaque ? 0xff000000 : 0); }
        }
    }
    if (pixels) CFRelease(pixels); if (image) CGImageRelease(image); if (s) CFRelease(s); CFRelease(d); return out;
}
static void freePixels(void *info, const void *data, size_t size) { free((void *)data); }

@interface SOWPictureSource : O2ImageSource { @public CFDataRef _data; sow_picture *_picture; struct sow_info _info; } @end
@implementation SOWPictureSource
- (void)dealloc { if (_picture) closePicture(_picture); if (_data) CFRelease(_data); [super dealloc]; }
- (CFStringRef)type {
    switch (_info.kind) {
    case SOW_WEBP: return CFSTR("org.webmproject.webp");
    case SOW_AVIF: return _info.loops < 0 ? CFSTR("public.avif") : CFSTR("public.avis");
    case SOW_GIF: return CFSTR("com.compuserve.gif");
    case SOW_APNG: return CFSTR("public.png");
    case SOW_ICO: return CFSTR("com.microsoft.ico");
    case SOW_CUR: return CFSTR("com.microsoft.cur");
    default: return CFSTR("com.microsoft.bmp");
    }
}
- (NSUInteger)count { return _info.frames ?: _info.width > 0; }  // while loading, the size can be known before the first frame
- (CFDictionaryRef)copyPropertiesAtIndex:(NSUInteger)i options:(CFDictionaryRef)o {
    if (i >= self.count) return NULL;
    struct sow_frame f = pictureFrame(_picture, i); BOOL icon = _info.kind == SOW_ICO || _info.kind == SOW_CUR;
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithObjectsAndKeys:@(icon ? f.width : _info.width), kCGImagePropertyPixelWidth, @(icon ? f.height : _info.height), kCGImagePropertyPixelHeight, nil];
    if (_info.orientation != 1) d[(id)kCGImagePropertyOrientation] = @(_info.orientation);
    if (_info.kind == SOW_CUR) { d[@"hotspotX"] = @(f.hotX); d[@"hotspotY"] = @(f.hotY); }
    if (_info.loops >= 0) {
        NSNumber *delay = @(f.delay / 1000.0); NSString *key = _info.kind == SOW_WEBP ? @"{WebP}" : _info.kind == SOW_AVIF ? @"{AVIS}" : _info.kind == SOW_GIF ? @"{GIF}" : @"{PNG}";
        d[key] = @{ @"DelayTime": delay, @"UnclampedDelayTime": delay, @"LoopCount": @(_info.loops) };
    }
    return (CFDictionaryRef)[d retain];
}
- (id)createImageAtIndex:(NSUInteger)i options:(CFDictionaryRef)o {
    if (i >= _info.frames) return nil;
    BOOL icon = _info.kind == SOW_ICO || _info.kind == SOW_CUR; struct sow_frame f = pictureFrame(_picture, i); size_t w = icon ? f.width : _info.width, h = icon ? f.height : _info.height, n = w * h;
    uint32_t *pixels = calloc(n, 4), all = 0xff000000; if (!pixels) return nil;
    if (!decodePicture(_picture, i, pixels)) { free(pixels); return nil; }
    for (size_t p = 0; p < n; p++) all &= pixels[p];
    CGDataProviderRef data = CGDataProviderCreateWithData(NULL, pixels, n * 4, freePixels); CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGImageRef image = CGImageCreate(w, h, 8, 32, w * 4, space, kCGBitmapByteOrder32Little | (all == 0xff000000 ? kCGImageAlphaNoneSkipFirst : kCGImageAlphaPremultipliedFirst), data, NULL, false, kCGRenderingIntentDefault);
    CGColorSpaceRelease(space); CGDataProviderRelease(data); return (id)image;
}
@end

static id (*old_newSource)(id, SEL, O2DataProvider *, CFDictionaryRef);
static id newSource(id self, SEL s, O2DataProvider *provider, CFDictionaryRef options) {
    CFDataRef data = provider && codecs() ? O2DataProviderCopyData(provider) : NULL;
    sow_picture *p = data ? openPicture(CFDataGetBytePtr(data), CFDataGetLength(data), readPNG) : NULL;
    if (!p) { if (data) CFRelease(data); return old_newSource(self, s, provider, options); }
    SOWPictureSource *source = [[SOWPictureSource alloc] initWithDataProvider:provider options:(id)options];
    source->_data = data; source->_picture = p; source->_info = pictureInfo(p); return source;
}
static CFArrayRef types(void) {
    NSArray *had = [(id)CGImageSourceCopyTypeIdentifiers() autorelease]; if (!codecs()) return (CFArrayRef)[had retain];
    NSMutableOrderedSet *all = [NSMutableOrderedSet orderedSetWithArray:had]; [all addObjectsFromArray:@[@"org.webmproject.webp", @"public.avif", @"public.avis", @"com.microsoft.ico", @"com.microsoft.cur"]];
    return (CFArrayRef)[[all array] retain];
}
// Darling answers NULL, on which WebKit's canvas.toDataURL() crashes. These are the ones it can write.
static CFArrayRef writtenTypes(void) { return (CFArrayRef)[@[@"public.png", @"public.jpeg", @"com.compuserve.gif", @"public.tiff", @"com.microsoft.bmp", @"com.microsoft.ico"] retain]; }
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *n, *o; } iWritten = { (void *)writtenTypes, (void *)CGImageDestinationCopyTypeIdentifiers }, iTypes = { (void *)types, (void *)CGImageSourceCopyTypeIdentifiers };

// WebKit tells servers it takes JPEG XL and HEIC. There is no decoder for those here, so it must not.
static void (*old_setHeader)(id, SEL, NSString *, NSString *);
static void setHeader(id self, SEL s, NSString *value, NSString *field) {
    if ([value rangeOfString:@"image/jxl"].location != NSNotFound && [field caseInsensitiveCompare:@"Accept"] == NSOrderedSame)
        for (NSString *t in @[@"image/jxl,", @"image/heic,", @"image/heic-sequence,"]) value = [value stringByReplacingOccurrencesOfString:t withString:@""];
    old_setHeader(self, s, value, field);
}
__attribute__((constructor)) static void install(void) {
    Method m = class_getClassMethod(objc_getClass("O2ImageSource"), sel_registerName("newImageSourceWithDataProvider:options:"));
    if (m) *(IMP *)&old_newSource = method_setImplementation(m, (IMP)newSource);
    if ((m = class_getInstanceMethod([NSMutableURLRequest class], @selector(setValue:forHTTPHeaderField:)))) *(IMP *)&old_setHeader = method_setImplementation(m, (IMP)setHeader);
}
