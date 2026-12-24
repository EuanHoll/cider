// WebGL's uniform blocks (Babylon.js, Unity, three.js' newer renderer). ANGLE puts pointers to a shader's blocks into
// a buffer of their own and gives the shader that ("argument buffer"). Darling's Metal has no such thing. So the
// shader is rewritten to get each block itself (webgl.m), and here is what ANGLE fills that buffer with: it only
// notes what belongs where, and when the buffer is given to a shader the blocks are, one by one.
#import "sow.h"
#include "webglblocks.h"

// blocks for one shader, ANGLE's limit
enum { MOST = 12 };

@interface CiderBlocks : NSObject {
@public
    id buffer[MOST];
    NSUInteger offset[MOST];
}
@end

@implementation CiderBlocks

- (void)dealloc {
    for (int i = 0; i < MOST; i++)
        [buffer[i] release];
    [super dealloc];
}

@end

// On a buffer: offset -> its blocks. On an encoder: the buffer last given to the vertex and to the fragment shader
static char noted, given[2];

@interface CiderArgumentEncoder : NSObject {
    CiderBlocks *now;
}
@property (copy) NSString *label;
@end

@implementation CiderArgumentEncoder

- (NSUInteger)encodedLength {
    return MOST * 8;
}

- (NSUInteger)alignment {
    return 16;
}

- (void)setArgumentBuffer:(id)b offset:(NSUInteger)at {
    NSMutableDictionary *all = objc_getAssociatedObject(b, &noted);
    if (b && !all) {
        all = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(b, &noted, all, OBJC_ASSOCIATION_RETAIN);
    }
    CiderBlocks *had = now;
    now = [all[@(at)] retain];
    [had release];
    if (b && !now) {
        now = [CiderBlocks new];
        all[@(at)] = now;
    }
}

- (void)setBuffer:(id)b offset:(NSUInteger)at atIndex:(NSUInteger)i {
    if (!now || i >= MOST) return;
    id had = now->buffer[i];
    now->buffer[i] = [b retain];
    now->offset[i] = at;
    [had release];
}

- (void)setBuffers:(const id *)b offsets:(const NSUInteger *)at withRange:(NSRange)r {
    for (NSUInteger i = 0; i < r.length; i++)
        [self setBuffer:b[i] offset:at[i] atIndex:r.location + i];
}

- (void)dealloc {
    [now release];
    [_label release];
    [super dealloc];
}

@end

typedef void (*Give)(id, SEL, id, NSUInteger, NSUInteger);
typedef void (*Move)(id, SEL, NSUInteger, NSUInteger);
static Give old_give[2];
static Move old_move[2];

static BOOL blocks(id self, int stage, id buffer, NSUInteger at) {
    NSDictionary *all = buffer ? objc_getAssociatedObject(buffer, &noted) : nil;
    if (!all) return NO;
    objc_setAssociatedObject(self, &given[stage], buffer, OBJC_ASSOCIATION_RETAIN);
    CiderBlocks *b = all[@(at)];
    SEL s = stage ? @selector(setFragmentBuffer:offset:atIndex:) : @selector(setVertexBuffer:offset:atIndex:);
    if (b) {
        for (int i = 0; i < MOST; i++)
            if (b->buffer[i]) old_give[stage](self, s, b->buffer[i], b->offset[i], CIDER_BLOCK_AT(i));
    }
    return YES;
}

static void vertexBuffer(id self, SEL s, id b, NSUInteger at, NSUInteger i) {
    if (!blocks(self, 0, b, at)) old_give[0](self, s, b, at, i);
}

static void fragmentBuffer(id self, SEL s, id b, NSUInteger at, NSUInteger i) {
    if (!blocks(self, 1, b, at)) old_give[1](self, s, b, at, i);
}

static void vertexMove(id self, SEL s, NSUInteger at, NSUInteger i) {
    if (i != CIDER_BLOCKS_AT || !blocks(self, 0, objc_getAssociatedObject(self, &given[0]), at))
        old_move[0](self, s, at, i);
}

static void fragmentMove(id self, SEL s, NSUInteger at, NSUInteger i) {
    if (i != CIDER_BLOCKS_AT || !blocks(self, 1, objc_getAssociatedObject(self, &given[1]), at))
        old_move[1](self, s, at, i);
}

static id encoder(id self, SEL s, NSUInteger i) { return [CiderArgumentEncoder new]; }

__attribute__((constructor)) static void start(void) {
    Class f = objc_getClass("MTLFunctionInternal"), e = objc_getClass("MTLRenderCommandEncoderInternal");
    if (!strstr(getprogname(), "WebKit") || !f || !e) return;
    Method m = class_getInstanceMethod(f, sel_getUid("newArgumentEncoderWithBufferIndex:"));
    if (m) method_setImplementation(m, (IMP)encoder);

    struct {
        const char *name;
        IMP new;
        void *old;
    } all[] = {{"setVertexBuffer:offset:atIndex:", (IMP)vertexBuffer, &old_give[0]},
               {"setFragmentBuffer:offset:atIndex:", (IMP)fragmentBuffer, &old_give[1]},
               {"setVertexBufferOffset:atIndex:", (IMP)vertexMove, &old_move[0]},
               {"setFragmentBufferOffset:atIndex:", (IMP)fragmentMove, &old_move[1]}};

    for (int i = 0; i < 4; i++) {
        if ((m = class_getInstanceMethod(e, sel_getUid(all[i].name))))
            *(IMP *)all[i].old = method_setImplementation(m, all[i].new);
        else
            fprintf(stderr, "[compat] WebGL: no %s\n", all[i].name);
    }
}
