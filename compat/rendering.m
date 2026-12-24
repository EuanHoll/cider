// -[CALayer renderInContext:], which Darling lacks, and with it -[NSView displayRectIgnoringOpacity:inContext:]: a
// picture of a view and all in it. Safari takes one of the start page and of its other own pages for the previews of
// tabs; they were blank.
#import "sow.h"
#import <QuartzCore/QuartzCore.h>

// From the layer's own coordinates to the root's
static CGAffineTransform placed(CALayer *l, CALayer *root) {
    CGPoint o = [l convertPoint:CGPointZero toLayer:root], x = [l convertPoint:CGPointMake(1, 0) toLayer:root],
            y = [l convertPoint:CGPointMake(0, 1) toLayer:root];
    return CGAffineTransformMake(x.x - o.x, x.y - o.y, y.x - o.x, y.y - o.y, o.x, o.y);
}

static CGPathRef rounded(CGRect r, CGFloat radius) {
    radius = MIN(radius, MIN(r.size.width, r.size.height) / 2);
    return radius > 0 ? CGPathCreateWithRoundedRect(r, radius, radius, NULL) : CGPathCreateWithRect(r, NULL);
}

// Where the picture goes in the layer
static CGRect placeOf(CGImageRef i, CALayer *l) {
    CGRect b = l.bounds;
    NSString *g = l.contentsGravity;
    if (!g || [g isEqual:kCAGravityResize]) return b;
    CGFloat s = l.contentsScale ?: 1, w = CGImageGetWidth(i) / s, h = CGImageGetHeight(i) / s;
    if ([g isEqual:kCAGravityResizeAspect] || [g isEqual:kCAGravityResizeAspectFill]) {
        CGFloat x = b.size.width / w, y = b.size.height / h,
                k = [g isEqual:kCAGravityResizeAspect] ? MIN(x, y) : MAX(x, y);
        w *= k;
        h *= k;
    }
    return CGRectMake(CGRectGetMidX(b) - w / 2, CGRectGetMidY(b) - h / 2, w, h);
}

static void draw(CALayer *l, CALayer *root, CGContextRef c, CGAffineTransform above, int depth) {
    if (l.hidden || l.opacity <= 0 || depth > 60) return;
    CGAffineTransform here = l == root ? CGAffineTransformIdentity : placed(l, root);
    if (fabs(here.a * here.d - here.b * here.c) < 1e-9) return;
    CGContextSaveGState(c);
    CGContextConcatCTM(c, CGAffineTransformConcat(here, CGAffineTransformInvert(above)));
    BOOL layer = l.opacity < 1;
    if (layer) {
        CGContextSetAlpha(c, l.opacity);
        CGContextBeginTransparencyLayer(c, NULL);
    }
    CGPathRef shape = rounded(l.bounds, l.cornerRadius);
    if (l.masksToBounds) {
        CGContextAddPath(c, shape);
        CGContextClip(c);
    }
    if (l.backgroundColor) {
        CGContextSetFillColorWithColor(c, l.backgroundColor);
        CGContextAddPath(c, shape);
        CGContextFillPath(c);
    }
    CFTypeRef what = (CFTypeRef)l.contents;
    CGImageRef i = NULL;
    if (what && CFGetTypeID(what) == CGImageGetTypeID())
        i = (CGImageRef)what;
    else if ([(id)what isKindOfClass:[NSImage class]])
        i = [(NSImage *)what CGImageForProposedRect:NULL context:nil hints:nil];
    if (i) { // upright, whichever way the layer counts
        CGRect part = l.contentsRect, r = placeOf(i, l);
        CGImageRef cut =
            CGRectEqualToRect(part, CGRectMake(0, 0, 1, 1))
                ? NULL
                : CGImageCreateWithImageInRect(
                      i, CGRectMake(part.origin.x * CGImageGetWidth(i), part.origin.y * CGImageGetHeight(i),
                                    part.size.width * CGImageGetWidth(i), part.size.height * CGImageGetHeight(i)));
        CGContextSaveGState(c);
        if (here.d < 0) {
            CGContextTranslateCTM(c, 0, 2 * CGRectGetMidY(r));
            CGContextScaleCTM(c, 1, -1);
        }
        CGContextDrawImage(c, r, cut ?: i);
        CGContextRestoreGState(c);
        if (cut) CGImageRelease(cut);
    } else if ([l isKindOfClass:[CAShapeLayer class]] && [(CAShapeLayer *)l path]) {
        CAShapeLayer *s = (id)l;
        if (s.fillColor) {
            CGContextSetFillColorWithColor(c, s.fillColor);
            CGContextAddPath(c, s.path);
            CGContextFillPath(c);
        }
        if (s.strokeColor && s.lineWidth > 0) {
            CGContextSetStrokeColorWithColor(c, s.strokeColor);
            CGContextSetLineWidth(c, s.lineWidth);
            CGContextAddPath(c, s.path);
            CGContextStrokePath(c);
        }
    }
    for (CALayer *each in [l.sublayers sortedArrayWithOptions:NSSortStable
                                              usingComparator:^NSComparisonResult(CALayer *a, CALayer *b) {
                                                  return a.zPosition < b.zPosition   ? NSOrderedAscending
                                                         : a.zPosition > b.zPosition ? NSOrderedDescending
                                                                                     : NSOrderedSame;
                                              }])
        draw(each, root, c, here, depth + 1);
    if (l.borderWidth > 0 && l.borderColor) {
        CGPathRef edge =
            rounded(CGRectInset(l.bounds, l.borderWidth / 2, l.borderWidth / 2), l.cornerRadius - l.borderWidth / 2);
        CGContextSetStrokeColorWithColor(c, l.borderColor);
        CGContextSetLineWidth(c, l.borderWidth);
        CGContextAddPath(c, edge);
        CGContextStrokePath(c);
        CGPathRelease(edge);
    }
    CGPathRelease(shape);
    if (layer) CGContextEndTransparencyLayer(c);
    CGContextRestoreGState(c);
}

static void render(CALayer *self, SEL s, CGContextRef c) {
    if (c) draw(self, self, c, CGAffineTransformIdentity, 0);
}

static void display(NSView *self, SEL s, NSRect r, NSGraphicsContext *to) {
    if (!to || NSIsEmptyRect(r)) return;
    CGContextRef c = [to graphicsPort];
    if (!self.layer) {
        NSBitmapImageRep *b = [self bitmapImageRepForCachingDisplayInRect:r];
        if (!b) return;
        [self cacheDisplayInRect:r toBitmapImageRep:b];
        [NSGraphicsContext saveGraphicsState];
        [NSGraphicsContext setCurrentContext:to];
        [b drawInRect:r];
        [NSGraphicsContext restoreGraphicsState];
        return;
    }
    [self displayIfNeeded];
    CGContextSaveGState(c);
    CGContextClipToRect(c, r);
    render(self.layer, NULL, c);
    CGContextRestoreGState(c);
}

__attribute__((constructor)) static void start(void) {
    class_addMethod([CALayer class], @selector(renderInContext:), (IMP)render, "v@:^{CGContext=}");
    Method m = class_getInstanceMethod([NSView class], sel_registerName("displayRectIgnoringOpacity:inContext:"));
    if (m) method_setImplementation(m, (IMP)display);
}
