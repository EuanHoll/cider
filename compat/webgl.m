// WebGL: WebKit's ANGLE writes Metal shaders and Darling's Metal compiles them (on Vulkan). Three things on the way need help.
// First: its compiler does not know one thing they ask for, the place inside a triangle, which ANGLE only uses to work around a fault of Apple's own
// graphics chips. So it is always zero here.
#import "sow.h"
static id (*old_library)(id, SEL, NSString *, id, NSError **);
static id library(id self, SEL s, NSString *source, id options, NSError **e) {
    NSRange r = [source rangeOfString:@"[[barycentric_coord"];
    if (r.length) {
        NSMutableString *t = [[source mutableCopy] autorelease]; NSRange comma = [t rangeOfString:@"," options:NSBackwardsSearch range:NSMakeRange(0, r.location)], end = [t rangeOfString:@"]]" options:0 range:NSMakeRange(r.location, t.length - r.location)];
        if (comma.length && end.length) {
            [t deleteCharactersInRange:NSMakeRange(comma.location, NSMaxRange(end) - comma.location)];
            [t replaceOccurrencesOfString:@"= ANGLE_metal_BaryCoord;" withString:@"= metal::float3(0.0f);" options:0 range:NSMakeRange(0, t.length)]; source = t;
        }
    }
    // Nor does it take "any kind of texture" as a parameter, which is how the size of one is asked: written out for each kind.
    static NSString *const any = @"template <typename Texture>\nANGLE_ALWAYS_INLINE auto ANGLE_textureSize(\n    thread ANGLE_TextureEnv<Texture> &env,"; r = [source rangeOfString:any]; NSRange close = r.length ? [source rangeOfString:@"\n}" options:0 range:NSMakeRange(NSMaxRange(r), source.length - NSMaxRange(r))] : r;
    if (close.length) {
        NSString *body = [source substringWithRange:NSMakeRange(NSMaxRange(r), NSMaxRange(close) - NSMaxRange(r))]; NSMutableString *all = [NSMutableString string];
        for (NSString *k in @[ @"template <typename T>|metal::texture2d<T>", @"template <typename T>|metal::texturecube<T>", @"|metal::depth2d<float>", @"|metal::depthcube<float>" ]) { NSArray *q = [k componentsSeparatedByString:@"|"]; [all appendFormat:@"%@\nANGLE_ALWAYS_INLINE auto ANGLE_textureSize(\n    thread ANGLE_TextureEnv<%@> &env,%@\n", q[0], q[1], body]; }
        source = [source stringByReplacingCharactersInRange:NSMakeRange(r.location, NSMaxRange(close) - r.location) withString:all];
    }
    NSError *why = nil; id made = old_library(self, s, source, options, &why); if (!made) fprintf(stderr, "[compat] WebGL shader: %s\n", why.localizedDescription.UTF8String); if (e) *e = why; return made;
}
// Pictures with several samples per pixel come out empty when a shader reads them, which is how ANGLE ends each frame. So textures get one sample here;
// ANGLE asks the texture itself for the rest. Edges are rougher, but there is a picture.
static void (*old_count)(id, SEL, NSUInteger), (*old_type)(id, SEL, NSUInteger);
static void count(id self, SEL s, NSUInteger n) { old_count(self, s, 1); }
static void type(id self, SEL s, NSUInteger t) { old_type(self, s, t == 4 ? 2 : t == 8 ? 3 : t); }  // MTLTextureType2DMultisample and its array

// The last step of a frame copies ANGLE's picture into the one the page shows, with a shader that comes precompiled. Its arguments depend on constants
// that are worked out from other constants; Darling's translation loses the picture there. This is the same for an ordinary picture, in source form.
// After blit.metal of the ANGLE project (Copyright 2019 The ANGLE Project Authors, BSD licence).
static NSString *const copying = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"constant bool premultiply [[function_constant(1)]]; constant bool unmultiply [[function_constant(2)]]; constant bool toSRGB [[function_constant(3)]];\n"
"struct Options { float4 corners; int level; int layer; bool luminance; bool swapXY; };\n"
"struct Point { float4 position [[position]]; float2 at [[center_no_perspective, user(locn1)]]; };\n"
"vertex Point blitVS(uint i [[vertex_id]], constant Options &o [[buffer(0)]]) {\n"
"  Point p; bool right = (i & 2u) != 0u, up = (i & 1u) != 0u; p.position = float4(right ? 1.0f : -1.0f, up ? 1.0f : -1.0f, 0.0f, 1.0f);\n"
"  p.at = float2(right ? o.corners.z : o.corners.x, up ? o.corners.w : o.corners.y); if (o.swapXY) p.at = p.at.yx; return p;\n"
"}\n"
"struct Result { float4 color [[color(0)]]; };\n"
"fragment Result blitFloatFS(Point p [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant Options &o [[buffer(0)]]) {\n"
"  float4 c = t.sample(s, p.at, level(float(o.level)));\n"
"  if (toSRGB) { float3 low = c.xyz * 12.92f, high = 1.055f * pow(max(c.xyz, float3(0.0f)), float3(1.0f / 2.4f)) - 0.055f; c.xyz = select(high, low, c.xyz <= float3(0.0031308f)); }\n"
"  if (unmultiply) { if (c.w != 0.0f) c.xyz = c.xyz / c.w; }\n"
"  if (premultiply) c.xyz = c.xyz * c.w;\n"
"  if (o.luminance) c = float4(c.x, c.x, c.x, c.w);\n"
"  Result r; r.color = c; return r;\n"
"}\n";
@interface NSObject (SOWMetal) - (id)device; - (NSString *)label; - (id)newFunctionWithName:(NSString *)n; - (id)newFunctionWithName:(NSString *)n constantValues:(id)v error:(NSError **)e; @end
static id ours(id library) {  // compiled once
    static id made; static dispatch_once_t once; dispatch_once(&once, ^{ NSError *e = nil; made = old_library([library device], sel_getUid("newLibraryWithSource:options:error:"), copying, nil, &e); if (!made) fprintf(stderr, "[compat] WebGL's copying shader: %s\n", e.description.UTF8String); });
    return made;
}
static char kind;  // on the constants: the type of the source
static void (*old_named)(id, SEL, const void *, NSUInteger, NSString *), (*old_indexed)(id, SEL, const void *, NSUInteger, NSUInteger);
static void named(id self, SEL s, const void *v, NSUInteger t, NSString *name) { if ([name isEqual:@"kSourceTextureType"]) objc_setAssociatedObject(self, &kind, @(*(const int *)v), OBJC_ASSOCIATION_RETAIN); old_named(self, s, v, t, name); }
static void indexed(id self, SEL s, const void *v, NSUInteger t, NSUInteger i) { if (i == 4 && t == 29) objc_setAssociatedObject(self, &kind, @(*(const int *)v), OBJC_ASSOCIATION_RETAIN); old_indexed(self, s, v, t, i); }  // MTLDataTypeInt
static id (*old_plain)(id, SEL, NSString *), (*old_function)(id, SEL, NSString *, id, NSError **);
static id plain(id self, SEL s, NSString *name) { if ([name isEqual:@"blitVS"] && ours(self) && self != ours(self)) return old_plain(ours(self), s, name); return old_plain(self, s, name); }
static id function(id self, SEL s, NSString *name, id values, NSError **e) {
    NSNumber *k = objc_getAssociatedObject(values, &kind);
    if ([name isEqual:@"blitFloatFS"] && k && !k.intValue && ours(self) && self != ours(self)) return old_function(ours(self), s, name, values, e);
    return old_function(self, s, name, values, e);
}
#define REPLACE(class, name, new, old) { Method m = class_getInstanceMethod(objc_getClass(class), sel_getUid(name)); if (m) old = (void *)method_setImplementation(m, (IMP)new); else fprintf(stderr, "[compat] WebGL: no %s\n", name); }
__attribute__((constructor)) static void start(void) {
    if (!strstr(getprogname(), "WebKit") || !objc_getClass("MTLDeviceInternal")) return;
    REPLACE("MTLDeviceInternal", "newLibraryWithSource:options:error:", library, old_library) REPLACE("MTLTextureDescriptor", "setSampleCount:", count, old_count) REPLACE("MTLTextureDescriptor", "setTextureType:", type, old_type)
    REPLACE("MTLFunctionConstantValues", "setConstantValue:type:withName:", named, old_named) REPLACE("MTLFunctionConstantValues", "setConstantValue:type:atIndex:", indexed, old_indexed)
    REPLACE("MTLLibraryInternal", "newFunctionWithName:", plain, old_plain) REPLACE("MTLLibraryInternal", "newFunctionWithName:constantValues:error:", function, old_function)
}
