// WebGL: WebKit's ANGLE writes Metal shaders and Darling's Metal compiles them (on Vulkan). Some things on the way
// need help.
// First: its compiler does not know one thing they ask for, the place inside a triangle, which ANGLE only uses to
// work around a fault of Apple's own graphics chips. So it is always zero here.
#include "interpose.h"
#import "sow.h"
#include "webglblocks.h"
#include "webglstore.h"
#include <dlfcn.h>
#include <pthread.h>
#import <OpenGL/OpenGL.h>
#import <IOSurface/IOSurfaceRef.h>
static id (*old_library)(id, SEL, NSString *, id, NSError **);

// An array of pictures (the shadows of several lights) becomes one parameter for each, "array<depth2d<float>, 2> name
// [[texture(3)]]", used as "name[0]". The same for the struct that ANGLE keeps them in, and functions get the parts
// of that as references: as values they are not known either.
static NSArray *matches(NSString *pattern, NSString *text) {
    return [[NSRegularExpression regularExpressionWithPattern:pattern options:0
                                                        error:NULL] matchesInString:text
                                                                            options:0
                                                                              range:NSMakeRange(0, text.length)];
}

static NSString *separate(NSString *source) {
    if (![source containsString:@"ANGLE_TextureEnv<"]) return source;
    NSMutableString *t = [[source mutableCopy] autorelease];
    for (NSTextCheckingResult *m in matches(
             @"metal::array<(metal::[a-z0-9_]+(?:<[^<>]*>)?|ANGLE_TextureEnv<[^;,]*>), ([0-9]+)> (\\w+)(?: "
             @"\\[\\[(texture|sampler)\\(([0-9]+)\\)\\]\\])?(?=[,;)])",
             source)
             .reverseObjectEnumerator) {
        NSString *type = [source substringWithRange:[m rangeAtIndex:1]],
                 *name = [source substringWithRange:[m rangeAtIndex:3]];
        int n = [source substringWithRange:[m rangeAtIndex:2]].intValue;
        BOOL place = [m rangeAtIndex:4].length > 0;
        if (!place && ![type hasPrefix:@"ANGLE"]) continue;
        NSMutableArray *all = [NSMutableArray array];
        for (int i = 0; i < n; i++) {
            [all addObject:place
                               ? [NSString stringWithFormat:@"%@ %@_at%d [[%@(%d)]]", type, name, i,
                                                            [source substringWithRange:[m rangeAtIndex:4]],
                                                            [source substringWithRange:[m rangeAtIndex:5]].intValue + i]
                               : [NSString stringWithFormat:@"%@ %@_at%d", type, name, i]];
        }
        NSUInteger end = NSMaxRange(m.range);
        for (int i = 0; i < n; i++) {
            [t replaceOccurrencesOfString:[NSString stringWithFormat:@"%@[%d]", name, i]
                               withString:[NSString stringWithFormat:@"%@_at%d", name, i]
                                  options:0
                                    range:NSMakeRange(end, t.length - end)];
        }
        [t replaceCharactersInRange:m.range withString:[all componentsJoinedByString:place ? @", " : @"; "]];
    }
    [[NSRegularExpression
        regularExpressionWithPattern:@"([(,] ?)(ANGLE_TextureEnv<metal::[a-z0-9_]+(?:<[a-z0-9_:]+>)?>) (\\w+)(?=[,)])"
                             options:0
                               error:NULL] replaceMatchesInString:t
                                                          options:0
                                                            range:NSMakeRange(0, t.length)
                                                     withTemplate:@"$1thread $2 &$3"];
    return t;
}

// Uniform blocks come in a struct of pointers, which it does not take. Each function gets the blocks themselves; for
// the one that gets them from outside see webglblocks.m.
static NSString *blocks(NSString *source) {
    NSRange r = [source rangeOfString:@"struct ANGLE_UniformBuffer\n{"];
    if (!r.length) return source;
    NSRange end = [source rangeOfString:@"\n};"
                                options:0
                                  range:NSMakeRange(NSMaxRange(r), source.length - NSMaxRange(r))];
    if (!end.length) return source;
    NSString *list = [source substringWithRange:NSMakeRange(NSMaxRange(r), end.location - NSMaxRange(r))];
    NSMutableArray *asked = [NSMutableArray array], *outside = [NSMutableArray array], *passed = [NSMutableArray array];
    NSMutableString *t = [[[source substringFromIndex:NSMaxRange(end)] mutableCopy] autorelease];
    for (NSTextCheckingResult *m in matches(@"constant (\\w+) \\* ?(\\w+) ?\\[\\[id\\(([0-9]+)\\)\\]\\];", list)) {
        NSString *type = [list substringWithRange:[m rangeAtIndex:1]],
                 *name = [list substringWithRange:[m rangeAtIndex:2]];
        int i = [list substringWithRange:[m rangeAtIndex:3]].intValue;
        if (i >= 12) return source;
        [passed addObject:[@"CIDER_" stringByAppendingString:name]];
        [asked addObject:[NSString stringWithFormat:@"constant %@ & CIDER_%@", type, name]];
        [outside addObject:[NSString stringWithFormat:@"%@ [[buffer(%d)]]", asked.lastObject, CIDER_BLOCK_AT(i)]];
        [t replaceOccurrencesOfString:[NSString stringWithFormat:@"(*ANGLE_uniformBuffer.%@)", name]
                           withString:passed.lastObject
                              options:0
                                range:NSMakeRange(0, t.length)];
    }
    if (!asked.count) return source;
    NSString *all = [passed componentsJoinedByString:@", "];
    for (NSArray *k in @[
             @[
                 @"constant ANGLE_UniformBuffer & ANGLE_uniformBuffer [[buffer(24)]]",
                 [outside componentsJoinedByString:@", "]
             ],
             @[ @"constant ANGLE_UniformBuffer & ANGLE_uniformBuffer", [asked componentsJoinedByString:@", "] ],
             @[ @"(ANGLE_uniformBuffer,", [NSString stringWithFormat:@"(%@,", all] ],
             @[ @"(ANGLE_uniformBuffer)", [NSString stringWithFormat:@"(%@)", all] ]
         ])
        [t replaceOccurrencesOfString:k[0] withString:k[1] options:0 range:NSMakeRange(0, t.length)];
    return [[source substringToIndex:NSMaxRange(end)] stringByAppendingString:t];
}

@interface NSObject (SOWOptions)
- (NSDictionary *)preprocessorMacros;
@end

static id translated(id self, SEL s, NSString *source, id options, NSError **e) {
    source = blocks(separate(source));
    NSRange r = [source rangeOfString:@"[[barycentric_coord"];
    if (r.length) {
        NSMutableString *t = [[source mutableCopy] autorelease];
        NSRange comma = [t rangeOfString:@"," options:NSBackwardsSearch range:NSMakeRange(0, r.location)],
                end = [t rangeOfString:@"]]" options:0 range:NSMakeRange(r.location, t.length - r.location)];
        if (comma.length && end.length) {
            [t deleteCharactersInRange:NSMakeRange(comma.location, NSMaxRange(end) - comma.location)];
            [t replaceOccurrencesOfString:@"= ANGLE_metal_BaryCoord;"
                               withString:@"= metal::float3(0.0f);"
                                  options:0
                                    range:NSMakeRange(0, t.length)];
            source = t;
        }
    }
    // Nor does it take "any kind of texture" as a parameter, which is how the size of one is asked: written out for
    // each kind.
    static NSString *const any = @"template <typename Texture>\nANGLE_ALWAYS_INLINE auto ANGLE_textureSize(\n    "
                                 @"thread ANGLE_TextureEnv<Texture> &env,";
    r = [source rangeOfString:any];
    NSRange close = r.length ? [source rangeOfString:@"\n}"
                                             options:0
                                               range:NSMakeRange(NSMaxRange(r), source.length - NSMaxRange(r))]
                             : r;
    if (close.length) {
        NSString *body = [source substringWithRange:NSMakeRange(NSMaxRange(r), NSMaxRange(close) - NSMaxRange(r))];
        NSMutableString *all = [NSMutableString string];
        for (NSString *k in @[
                 @"template <typename T>|metal::texture2d<T>", @"template <typename T>|metal::texturecube<T>",
                 @"|metal::depth2d<float>", @"|metal::depthcube<float>"
             ]) {
            NSArray *q = [k componentsSeparatedByString:@"|"];
            [all appendFormat:
                     @"%@\nANGLE_ALWAYS_INLINE auto ANGLE_textureSize(\n    thread ANGLE_TextureEnv<%@> &env,%@\n",
                     q[0], q[1], body];
        }
        source = [source stringByReplacingCharactersInRange:NSMakeRange(r.location, NSMaxRange(close) - r.location)
                                                 withString:all];
    }
    // inverse() of a matrix: "metal::matrix<T, 4, 4>" as a type is not known to it, "float4x4" is. Pages work with
    // float only.
    r = [source rangeOfString:@"template <typename T>\nANGLE_ALWAYS_INLINE metal::matrix<T, "];
    close = r.length ? [source rangeOfString:@"\n}"
                                     options:0
                                       range:NSMakeRange(NSMaxRange(r), source.length - NSMaxRange(r))]
                     : r;
    if (close.length) {
        NSUInteger from = r.location + strlen("template <typename T>\n");
        NSMutableString *body =
            [[[source substringWithRange:NSMakeRange(from, close.location - from)] mutableCopy] autorelease];
        for (NSArray *k in
             @[ @[ @"metal::matrix<T, (\\d), (\\d)>", @"metal::float$1x$2" ], @[ @"\\bT\\b", @"float" ] ]) {
            [[NSRegularExpression regularExpressionWithPattern:k[0] options:0
                                                         error:NULL] replaceMatchesInString:body
                                                                                    options:0
                                                                                      range:NSMakeRange(0, body.length)
                                                                               withTemplate:k[1]];
        }
        source = [source stringByReplacingCharactersInRange:NSMakeRange(r.location, close.location - r.location)
                                                 withString:body];
    }
    // Whole numbers from fractions, several at once: it only knows the limits of a single one.
    r = [source rangeOfString:@"template <typename X, typename Y>\nANGLE_ALWAYS_INLINE X ANGLE_ftoi(Y y)"];
    if (r.length && matches(@"ANGLE_ftoi<metal::u?int[234]>\\(", source).count) {
        NSMutableString *t = [[source mutableCopy] autorelease], *own = [NSMutableString string];
        for (int n = 2; n <= 4; n++) {
            for (int u = 0; u < 2; u++) {
                NSString *k = [NSString stringWithFormat:@"%@int%d", u ? @"u" : @"", n];
                [t replaceOccurrencesOfString:[NSString stringWithFormat:@"ANGLE_ftoi<metal::%@>(", k]
                                   withString:[NSString stringWithFormat:@"CIDER_%@(", k]
                                      options:0
                                        range:NSMakeRange(0, t.length)];
                [own appendFormat:@"ANGLE_ALWAYS_INLINE metal::%@ CIDER_%@(metal::float%d y)\n{\n    return "
                                  @"metal::%@(metal::clamp(y, metal::float%d(%@), metal::float%d(%@)));\n}\n",
                                  k, k, n, k, n, u ? @"0.0f" : @"-2147483648.0f", n,
                                  u ? @"4294967040.0f" : @"2147483520.0f"];
            }
        }
        [t insertString:own atIndex:r.location];
        source = t;
    }
    // What a shader writes for a picture that is not there (only the stencil is drawn, or the picture is switched
    // off): Apple's compiler passes over the mark, this one refused the shader and Figma's files stayed white. Such a
    // colour gets a place where no picture is.
    if ([source containsString:@"[[__unassigned_output__]]"]) {
        NSMutableString *t = [[source mutableCopy] autorelease];
        for (int i = 7; i >= 0; i--) {
            NSString *place = [NSString stringWithFormat:@"[[color(%d)]]", i];
            if ([t containsString:place]) continue;
            NSRange next = [t rangeOfString:@"[[__unassigned_output__]]"];
            if (!next.length) break;
            [t replaceCharactersInRange:next withString:place];
        }
        source = t;
    }
    NSDictionary *words = [options preprocessorMacros];
    NSMutableString *given = [NSMutableString string];
    for (NSString *k in [words.allKeys sortedArrayUsingSelector:@selector(compare:)])
        [given appendFormat:@"%@=%@\n", k, words[k]];
    SOWShaderWords(given.UTF8String);
    NSError *why = nil;
    id made = old_library(self, s, source, options, &why);
    SOWShaderWords(NULL);
    if (!made) fprintf(stderr, "[compat] WebGL shader: %s\n", why.localizedDescription.UTF8String);
    if (e) *e = why;
    if (!made && (getenv("CIDER_SHADERS") || SOWOldWay("print-shaders")))
        fprintf(stderr, "[SHD\n%s\nSHD]\n", source.UTF8String);
    return made;
}

// ANGLE has its shaders made one after another on the thread that draws, when the page links its programs: a drawing
// program links a hundred before its first picture, and needs ten of them for that. On a busy PC it took longer than
// the 15 seconds that WebKit waits for an answer, and the page lost its picture for good. So a program gets its
// shaders at once as one that is still being made, by several threads; whoever wants to draw with it waits for that
// one only, or makes it if none has begun to.
// state: 1 is being made, 2 is there
@interface SOWLaterLibrary : NSObject {
@public
    id device, options, made;
    NSString *source, *name;
    NSError *why;
    int state;
    pthread_mutex_t lock;
    pthread_cond_t done;
}
@end

@interface NSObject (SOWLibrary)
- (id)newFunctionWithName:(NSString *)n;
- (id)newFunctionWithName:(NSString *)n constantValues:(id)v error:(NSError **)e;
- (void)setLabel:(NSString *)l;
@end

@implementation SOWLaterLibrary

- (id)made:(BOOL)wait {
    pthread_mutex_lock(&lock);
    BOOL mine = !state;
    if (mine) {
        state = 1;
    } else {
        while (wait && state < 2)
            pthread_cond_wait(&done, &lock);
    }
    pthread_mutex_unlock(&lock);
    if (!mine) return made;
    @autoreleasepool {
        NSError *e = nil;
        made = translated(device, sel_getUid("newLibraryWithSource:options:error:"), source, options, &e);
        why = [e retain];
    }
    pthread_mutex_lock(&lock);
    if (name) [made setLabel:name];
    state = 2;
    pthread_cond_broadcast(&done);
    pthread_mutex_unlock(&lock);
    [source release];
    source = nil;
    [options release];
    options = nil;
    return made;
}

- (void)dealloc {
    [device release];
    [options release];
    [made release];
    [source release];
    [name release];
    [why release];
    pthread_mutex_destroy(&lock);
    pthread_cond_destroy(&done);
    [super dealloc];
}

- (id)device {
    return device;
}

- (NSString *)label {
    return name;
}

- (void)setLabel:(NSString *)l {
    pthread_mutex_lock(&lock);
    [name autorelease];
    name = [l copy];
    BOOL there = state == 2;
    pthread_mutex_unlock(&lock);
    if (there) [made setLabel:l];
}

- (id)newFunctionWithName:(NSString *)n {
    return [[self made:YES] newFunctionWithName:n];
}

- (id)newFunctionWithName:(NSString *)n constantValues:(id)v error:(NSError **)e {
    id l = [self made:YES];
    if (!l) {
        if (e) *e = why;
        return nil;
    }
    return [l newFunctionWithName:n constantValues:v error:e];
}

- (NSArray *)functionNames {
    return [[self made:YES] functionNames] ?: @[];
}

- (id)forwardingTargetForSelector:(SEL)s {
    return [self made:YES];
}

- (BOOL)respondsToSelector:(SEL)s {
    return [super respondsToSelector:s] || [objc_getClass("MTLLibraryInternal") instancesRespondToSelector:s];
}

- (BOOL)conformsToProtocol:(Protocol *)p {
    return [super conformsToProtocol:p] || [objc_getClass("MTLLibraryInternal") conformsToProtocol:p];
}

@end

static id library(id self, SEL s, NSString *source, id options, NSError **e) {
    static BOOL at_once;
    static int most, busy;
    static NSMutableArray *asked;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        at_once = SOWOldWay("shaders-at-once");
        asked = [NSMutableArray new];
        most = MAX(2, MIN(8, (int)[NSProcessInfo processInfo].activeProcessorCount / 2));
    });
    if (at_once || ![source containsString:@"ANGLE_"]) return translated(self, s, source, options, e);
    SOWLaterLibrary *l = [SOWLaterLibrary new];
    pthread_mutex_init(&l->lock, NULL);
    pthread_cond_init(&l->done, NULL);
    l->device = [self retain];
    l->options = [options retain];
    l->source = [source copy];
    if (e) *e = nil;
    BOOL more;
    @synchronized(asked) {
        [asked addObject:l];
        more = busy < most;
        busy += more;
    }
    if (more) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (;;) {
                SOWLaterLibrary *n;
                @synchronized(asked) {
                    if (!asked.count) {
                        busy--;
                        return;
                    }
                    n = [asked[0] retain];
                    [asked removeObjectAtIndex:0];
                }
                [n made:NO];
                [n release];
            }
        });
    }
    return l;
}

// The last step of a frame copies ANGLE's picture into the one the page shows, with a shader that comes precompiled.
// Its arguments depend on constants that are worked out from other constants; Darling's translation loses the picture
// there. This is the same in source form, for an ordinary picture and for one with several samples per pixel (smooth
// edges).
// After blit.metal of the ANGLE project (Copyright 2019 The ANGLE Project Authors, BSD licence).
static NSString *const copying =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "constant bool premultiply [[function_constant(1)]]; constant bool unmultiply [[function_constant(2)]]; constant "
     "bool toSRGB [[function_constant(3)]];\n"
     "struct Options { float4 corners; int level; int layer; bool luminance; bool swapXY; };\n"
     "struct Point { float4 position [[position]]; float2 at [[center_no_perspective, user(locn1)]]; };\n"
     "vertex Point blitVS(uint i [[vertex_id]], constant Options &o [[buffer(0)]]) {\n"
     "  Point p; bool right = (i & 2u) != 0u, up = (i & 1u) != 0u; p.position = float4(right ? 1.0f : -1.0f, up ? 1.0f "
     ": -1.0f, 0.0f, 1.0f);\n"
     "  p.at = float2(right ? o.corners.z : o.corners.x, up ? o.corners.w : o.corners.y); if (o.swapXY) p.at = "
     "p.at.yx; return p;\n"
     "}\n"
     "struct Result { float4 color [[color(0)]]; };\n"
     "float4 finish(float4 c, constant Options &o) {\n"
     "  if (toSRGB) { float3 low = c.xyz * 12.92f, high = 1.055f * pow(max(c.xyz, float3(0.0f)), float3(1.0f / 2.4f)) "
     "- 0.055f; c.xyz = select(high, low, c.xyz <= float3(0.0031308f)); }\n"
     "  if (unmultiply) { if (c.w != 0.0f) c.xyz = c.xyz / c.w; }\n"
     "  if (premultiply) c.xyz = c.xyz * c.w;\n"
     "  if (o.luminance) c = float4(c.x, c.x, c.x, c.w);\n"
     "  return c;\n"
     "}\n"
     "fragment Result blitFloatFS(Point p [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], "
     "constant Options &o [[buffer(0)]]) {\n"
     "  Result r; r.color = finish(t.sample(s, p.at, level(float(o.level))), o); return r;\n"
     "}\n"
     "fragment Result blitManyFS(Point p [[stage_in]], texture2d_ms<float> t [[texture(0)]], constant Options &o "
     "[[buffer(0)]]) {\n"
     "  uint2 at = uint2(p.at * float2(float(t.get_width()), float(t.get_height()))); uint n = t.get_num_samples(); "
     "float4 c = float4(0.0f);\n"
     "  for (uint i = 0u; i < n; i++) c = c + t.read(at, i);\n"
     "  Result r; r.color = finish(c / float(n), o); return r;\n"
     "}\n";

@interface NSObject (SOWMetal)
- (id)device;
- (NSString *)label;
- (id)newFunctionWithName:(NSString *)n;
- (id)newFunctionWithName:(NSString *)n constantValues:(id)v error:(NSError **)e;
@end

// Our own shaders, compiled once
static id ours(id library) {
    static id made;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSError *e = nil;
        made = old_library([library device], sel_getUid("newLibraryWithSource:options:error:"), copying, nil, &e);
        if (!made) fprintf(stderr, "[compat] WebGL's copying shader: %s\n", e.description.UTF8String);
    });
    return made;
}

// Values that are the same in a whole triangle ("flat") come from its last corner in WebGL and from its first in
// Metal. So ANGLE first has the graphics card write the corners in another order, with one more precompiled shader
// that gets lost the same way. In source form, with its key written in. After rewrite_indices.metal of the ANGLE
// project (Copyright 2021 The ANGLE Project Authors, BSD licence).
static NSString *const ordering =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "void write(device INDEX *to, constant uint &count, uint shape, READ uint first) {\n"
     "  uint at[3]; uint n = MODE == 0u ? 1u : MODE < 4u ? 2u : 3u, start = MODE == 1u ? shape * 2u : MODE == 4u ? "
     "shape * 3u : shape; at[0] = start; at[1] = 0u; at[2] = 0u;\n"
     "  if (n == 2u) { at[0] = start + 1u; at[1] = start; if (MODE == 2u && at[0] >= count) at[0] = 0u; }\n"
     "  if (n == 3u) { uint odd = MODE == 5u ? (shape & 1u) : 0u; at[0] = start + 2u; at[1] = MODE == 6u ? 0u : start "
     "+ odd; at[2] = start + 1u - odd; }\n"
     "  bool cut = false; for (uint i = 0u; i < n; i++) { uint v = at[i]; VALUE at[i] = v + first; }\n"
     "  for (uint i = 0u; i < n; i++) to[shape * n + i] = INDEX(cut ? LAST : at[i]);\n"
     "}\n";

static id orderer(id library, NSString *name, unsigned key, NSError **e) {
    static NSMutableDictionary *all;
    @synchronized(@"cider ordering") {
        if (!all) all = [NSMutableDictionary new];
        BOOL reads = [name isEqual:@"fixIndexBuffer"];
        NSString *k = [NSString stringWithFormat:@"%d %x", reads, key];
        id made = all[k];
        if (made) return [made retain];
        BOOL wide = (key >> 2 & 3) == 3;
        NSMutableString *t = [[ordering mutableCopy] autorelease];
        for (NSArray *w in @[
                 @[ @"READ", reads ? @"const device INDEX *from," : @"" ],
                 @[
                     @"VALUE", !reads ? @""
                               : key & 0x100
                                   ? @"if (v < count) v = uint(from[v]); else cut = true; if (v == LAST) cut = true;"
                                   : @"if (v < count) v = uint(from[v]); else cut = true;"
                 ],
                 @[ @"INDEX", wide ? @"uint" : @"ushort" ], @[ @"LAST", wide ? @"0xffffffffu" : @"0xffffu" ],
                 @[ @"MODE", [NSString stringWithFormat:@"%uu", key >> 4 & 15] ]
             ])
            [t replaceOccurrencesOfString:w[0] withString:w[1] options:0 range:NSMakeRange(0, t.length)];
        NSString *type = wide ? @"uint" : @"ushort";
        [t appendFormat:@"kernel void %@(%@device %@ *to [[buffer(1)]], constant uint &count [[buffer(2)]], constant "
                        @"uint &shapes [[buffer(3)]], %@uint shape [[thread_position_in_grid]]) {\n  if (shape < "
                        @"shapes) write(to, count, shape, %@);\n}\n",
                        name, reads ? [NSString stringWithFormat:@"const device %@ *from [[buffer(0)]], ", type] : @"",
                        type, reads ? @"" : @"constant uint &first [[buffer(4)]], ", reads ? @"from, 0u" : @"first"];
        NSError *why = nil;
        id l = old_library([library device], sel_getUid("newLibraryWithSource:options:error:"), t, nil, &why);
        made = [l newFunctionWithName:name];
        [l release];
        if (made) {
            all[k] = made;
        } else {
            fprintf(stderr, "[compat] WebGL's ordering shader: %s\n", why.localizedDescription.UTF8String);
            if (e) *e = why;
        }
        return made;
    }
}

static char kind, order; // on the constants: the type of the source, the key of the order
static void (*old_named)(id, SEL, const void *, NSUInteger, NSString *),
    (*old_indexed)(id, SEL, const void *, NSUInteger, NSUInteger);

static void named(id self, SEL s, const void *v, NSUInteger t, NSString *name) {
    if ([name isEqual:@"kSourceTextureType"])
        objc_setAssociatedObject(self, &kind, @(*(const int *)v), OBJC_ASSOCIATION_RETAIN);
    if ([name isEqual:@"fixIndexBufferKey"])
        objc_setAssociatedObject(self, &order, @(*(const unsigned *)v), OBJC_ASSOCIATION_RETAIN);
    old_named(self, s, v, t, name);
}

enum { MTL_DATA_TYPE_INT = 29 };

static void indexed(id self, SEL s, const void *v, NSUInteger t, NSUInteger i) {
    if (i == 4 && t == MTL_DATA_TYPE_INT)
        objc_setAssociatedObject(self, &kind, @(*(const int *)v), OBJC_ASSOCIATION_RETAIN);
    old_indexed(self, s, v, t, i);
}

static id (*old_plain)(id, SEL, NSString *), (*old_function)(id, SEL, NSString *, id, NSError **);

static id plain(id self, SEL s, NSString *name) {
    if ([name isEqual:@"blitVS"] && ours(self) && self != ours(self)) return old_plain(ours(self), s, name);
    return old_plain(self, s, name);
}

static id function(id self, SEL s, NSString *name, id values, NSError **e) {
    NSNumber *k = objc_getAssociatedObject(values, &order);
    if (k && k.unsignedIntValue & 0x200 && ([name isEqual:@"fixIndexBuffer"] || [name isEqual:@"genIndexBuffer"]))
        return orderer(self, name, k.unsignedIntValue, e);
    k = objc_getAssociatedObject(values, &kind);
    if ([name isEqual:@"blitFloatFS"] && k && k.intValue < 2 && ours(self) && self != ours(self))
        return old_function(ours(self), s, k.intValue ? @"blitManyFS" : name, values, e);
    return old_function(self, s, name, values, e);
}

// WebKit picks the graphics card by the number OpenGL gives for the screen's; Metal has another one for the same card
// and none is found. Without a number it takes the main card. ANGLE looks up the maker by Metal's number and refuses
// NVIDIA, whose Macs are too old for it; these are not Macs.
static unsigned long long nobody(id self, SEL s) { return 0; }

enum { REGISTRY_ID_LOW = 140, REGISTRY_ID_HIGH = 141 }; // kCGLRPRegistryIDLow, kCGLRPRegistryIDHigh

static CGLError describe(CGLRendererInfoObj info, GLint renderer, CGLRendererProperty property, GLint *value) {
    if (property == REGISTRY_ID_LOW || property == REGISTRY_ID_HIGH) return kCGLBadProperty;
    return CGLDescribeRenderer(info, renderer, property, value);
}

INTERPOSE(describe, CGLDescribeRenderer);

// On Windows a picture shared with other processes (an IOSurface) is not the graphics card's own memory. Metal copies
// what it drew into it when this process looks, but it is Safari that shows it. So look at once.
extern void _IOSurfaceGPUDidWrite(IOSurfaceRef s);

// Only for Metal: OpenGL calls this while it holds a lock that reading needs too.
static void wrote(IOSurfaceRef s) {
    Dl_info from;
    _IOSurfaceGPUDidWrite(s);
    if (dladdr(__builtin_return_address(0), &from) && from.dli_fname && strstr(from.dli_fname, "/OpenGL")) return;
    if (!IOSurfaceLock(s, kIOSurfaceLockReadOnly, NULL)) IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL);
}

INTERPOSE(wrote, _IOSurfaceGPUDidWrite);

#define SWAP(class, name, new, old)                                                 \
    {                                                                               \
        Method m = class_getInstanceMethod(objc_getClass(class), sel_getUid(name)); \
        if (m)                                                                      \
            old = (void *)method_setImplementation(m, (IMP) new);                   \
        else                                                                        \
            fprintf(stderr, "[compat] WebGL: no %s\n", name);                       \
    }

__attribute__((constructor)) static void start(void) {
    if (!strstr(getprogname(), "WebKit") || !objc_getClass("MTLDeviceInternal")) return;
    // Finished shaders are kept on disk (webglstore.m). Darling's own two stores lay in a folder whose name was
    // rubbish and another one each time, so nothing was ever found again. The one for precompiled shaders gets a
    // place that stays; the one for the graphics driver is off: it wrote all its megabytes anew after every new
    // shader (a fifth of the time while one of Figma's files opened), and the driver keeps such a store itself.
    if (!SOWOldWay("shaders")) {
        NSString *kept = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/com.apple.WebKit.GPU"];
        SOWShaderFolder([kept stringByAppendingPathComponent:@"Sources"]);
        setenv("INDIUM_TRANSLATION_CACHE_DIR",
               [kept stringByAppendingPathComponent:@"Shaders"].fileSystemRepresentation, 0);
        setenv("INDIUM_PIPELINE_CACHE_DIR", "off", 0);
    }
    Method n = class_getInstanceMethod(objc_getClass("MTLDeviceInternal"), sel_getUid("registryID"));
    if (n) method_setImplementation(n, (IMP)nobody);
    SWAP("MTLDeviceInternal", "newLibraryWithSource:options:error:", library, old_library)
    SWAP("MTLFunctionConstantValues", "setConstantValue:type:withName:", named, old_named)
    SWAP("MTLFunctionConstantValues", "setConstantValue:type:atIndex:", indexed, old_indexed)
    SWAP("MTLLibraryInternal", "newFunctionWithName:", plain, old_plain)
    SWAP("MTLLibraryInternal", "newFunctionWithName:constantValues:error:", function, old_function)
}
