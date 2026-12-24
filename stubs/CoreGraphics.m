// CoreGraphics functions WebKit draws with, in terms of the ones Darling has.
typedef struct {
    double x, y, width, height;
} Rect;

typedef const void *Ref;
extern Ref CGIOSurfaceContextCreate(Ref surface, unsigned long width, unsigned long height, unsigned long component,
                                    unsigned long pixel, Ref space, unsigned info);
extern Ref CGBitmapContextGetColorSpace(Ref context), CGColorSpaceCreateDeviceRGB(void),
    CGImageCreateWithImageInRect(Ref image, Rect r);
extern int CGContextGetType(Ref context);
extern void CGContextDrawImage(Ref context, Rect r, Ref image), CGImageRelease(Ref image);
extern unsigned long CGImageGetWidth(Ref image), CGImageGetHeight(Ref image);
extern void CGPathAddRoundedRect(Ref path, Ref transform, Rect r, double w, double h);

PROVIDE_C(Ref, surfaceContext, "_CGIOSurfaceContextCreateWithOptions",
          (Ref surface, unsigned long width, unsigned long height, unsigned long component, unsigned long pixel,
           Ref space, unsigned info, Ref options)) {
    return CGIOSurfaceContextCreate(surface, width, height, component, pixel, space, info);
}

PROVIDE_C(Ref, contextSpace, "_CGContextGetColorSpace", (Ref context)) {
    int type = CGContextGetType(context);
    if (type == 4 /* bitmap */ || type == 8 /* IOSurface */) return CGBitmapContextGetColorSpace(context);
    // A PDF: WebKit measures lines in one
    static Ref rgb;
    if (!rgb) rgb = CGColorSpaceCreateDeviceRGB();
    return rgb;
}

// Draw the part `from` of an image, in the image's own pixels from its top left, into `to`.
PROVIDE_C(void, drawPart, "_CGContextDrawImageFromRect", (Ref context, Rect to, Ref image, Rect from)) {
    if (from.x == 0 && from.y == 0 && from.width == CGImageGetWidth(image) && from.height == CGImageGetHeight(image)) {
        CGContextDrawImage(context, to, image);
        return;
    }
    Ref part = CGImageCreateWithImageInRect(image, from);
    if (!part) return;
    CGContextDrawImage(context, to, part);
    CGImageRelease(part);
}

// The corners of a "continuous" rectangle are slightly smoother; a plain rounded one is close.
PROVIDE_C(void, continuousRect, "_CGPathAddContinuousRoundedRect",
          (Ref path, Ref transform, Rect r, double w, double h)) {
    if (w > r.width / 2) w = r.width / 2;
    if (h > r.height / 2) h = r.height / 2;
    CGPathAddRoundedRect(path, transform, r, w, h);
}

PROVIDE_C(BOOL, nearlyEqual, "_CGFloatNearlyEqualToFloat", (double a, double b)) {
    double d = a > b ? a - b : b - a, m = a < 0 ? -a : a, n = b < 0 ? -b : b;
    if (n > m) m = n;
    if (m < 1) m = 1;
    return d <= m * 1e-6;
}

PROVIDE_C(BOOL, wideGamut, "_CGColorSpaceIsWideGamutRGB", (Ref space)) { return 0; }

PROVIDE_C(void, setProperty, "_CGContextSetProperty", (Ref context, Ref key, Ref value)) {}
