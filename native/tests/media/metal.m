// Metal on Windows' Vulkan: a triangle over a cleared picture, with one and with four samples for each pixel, read
// back. Prints PASS or what went wrong.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
static NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;\n"
                                 "vertex float4 v(uint i [[vertex_id]]) { float2 p[3] = {float2(-1, -1), float2(1, "
                                 "-1), float2(-1, 1)}; return float4(p[i], 0, 1); }\n"
                                 "fragment float4 f(constant float4 &c [[buffer(0)]]) { return c; }\n";
static int bad;
#define CHECK(ok, ...)                     \
    do {                                   \
        if (!(ok)) {                       \
            bad++;                         \
            printf("FAILED " __VA_ARGS__); \
            printf("\n");                  \
        }                                  \
    } while (0)

static id<MTLTexture> texture(id<MTLDevice> d, int samples) {
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                 width:64
                                                                                height:64
                                                                             mipmapped:NO];
    if (samples > 1) {
        t.textureType = MTLTextureType2DMultisample;
        t.sampleCount = samples;
        t.storageMode = MTLStorageModePrivate;
    }
    t.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [d newTextureWithDescriptor:t];
}

int main() {
    @autoreleasepool {
        id<MTLDevice> d = MTLCreateSystemDefaultDevice();
        if (!d) {
            printf("FAILED no device\n");
            return 1;
        }
        printf("%s\n", d.name.UTF8String);
        NSError *e = nil;
        id<MTLLibrary> l = [d newLibraryWithSource:source options:nil error:&e];
        if (!l) {
            printf("FAILED shaders: %s\n", e.description.UTF8String);
            return 1;
        }
        id<MTLCommandQueue> q = [d newCommandQueue];
        for (int samples = 1; samples <= 4; samples += 3) {
            MTLRenderPipelineDescriptor *p = [[MTLRenderPipelineDescriptor new] autorelease];
            p.vertexFunction = [l newFunctionWithName:@"v"];
            p.fragmentFunction = [l newFunctionWithName:@"f"];
            p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            p.sampleCount = samples;
            id<MTLRenderPipelineState> state = [d newRenderPipelineStateWithDescriptor:p error:&e];
            if (!state) {
                printf("FAILED pipeline: %s\n", e.description.UTF8String);
                return 1;
            }
            id<MTLTexture> one = texture(d, 1), many = samples > 1 ? texture(d, samples) : nil;
            id<MTLCommandBuffer> b = [q commandBuffer];
            MTLRenderPassDescriptor *r = [MTLRenderPassDescriptor renderPassDescriptor];
            r.colorAttachments[0].texture = many ?: one;
            r.colorAttachments[0].loadAction = MTLLoadActionClear;
            r.colorAttachments[0].clearColor = MTLClearColorMake(0.2, 0.4, 0.6, 1);
            r.colorAttachments[0].storeAction = many ? MTLStoreActionMultisampleResolve : MTLStoreActionStore;
            if (many) r.colorAttachments[0].resolveTexture = one;
            id<MTLRenderCommandEncoder> c = [b renderCommandEncoderWithDescriptor:r];
            float red[4] = {1, 0, 0, 1};
            [c setRenderPipelineState:state];
            [c setFragmentBytes:red length:16 atIndex:0];
            [c drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [c endEncoding];
            [b commit];
            [b waitUntilCompleted];
            CHECK(b.status == MTLCommandBufferStatusCompleted, "status %d: %s", (int)b.status,
                  b.error.description.UTF8String);
            unsigned char px[64 * 64 * 4];
            [one getBytes:px bytesPerRow:256 fromRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0];
            unsigned char *in = px + 50 * 256 + 10 * 4, *out = px + 10 * 256 + 50 * 4;
            int mixed = 0;
            for (int i = 0; i < 64; i++) {
                unsigned char x = px[i * 256 + i * 4 + 2];
                if (x > 60 && x < 250) mixed++;
            }
            CHECK(in[2] == 255 && !in[0], "%d samples, inside %d,%d,%d", samples, in[2], in[1], in[0]);
            CHECK(abs(out[0] - 153) < 2 && abs(out[2] - 51) < 2, "%d samples, outside %d,%d,%d", samples, out[2],
                  out[1], out[0]);
            CHECK(!mixed == (samples == 1), "%d samples, %d mixed pixels on the edge", samples, mixed);
            printf("%d samples: %d mixed pixels\n", samples, mixed);
        }
        printf(bad ? "FAIL\n" : "PASS\n");
        return bad;
    }
}
