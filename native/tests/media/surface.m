// A film's first frame the way WebKit gets it: decoded by VideoToolbox into an IOSurface, sent to another process
// through a Mach port.
#import <CoreFoundation/CoreFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurface.h>
#include <stdio.h>
#include <string.h>
#include <mach/mach.h>
#include <servers/bootstrap.h>

int main(int n, char **a) {
    setvbuf(stdout, 0, _IONBF, 0);
    int bad = 0;
    int w = 640, h = 360, bytes = 4;
    CFNumberRef W = CFNumberCreate(0, kCFNumberIntType, &w), H = CFNumberCreate(0, kCFNumberIntType, &h),
                B = CFNumberCreate(0, kCFNumberIntType, &bytes);
    const void *k[] = {kIOSurfaceWidth, kIOSurfaceHeight, kIOSurfaceBytesPerElement}, *v[] = {W, H, B};
    CFDictionaryRef d =
        CFDictionaryCreate(0, k, v, 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    IOSurfaceRef s = IOSurfaceCreate(d);
    printf("IOSurfaceCreate: %p id %x\n", s, s ? IOSurfaceGetID(s) : 0);
    if (!s) return 1;
    IOSurfaceLock(s, 0, 0);
    memset(IOSurfaceGetBaseAddress(s), 0x5a, 100);
    IOSurfaceUnlock(s, 0, 0);
    mach_port_t p = IOSurfaceCreateMachPort(s);
    IOSurfaceRef t = p ? IOSurfaceLookupFromMachPort(p) : 0;
    printf("port %x -> %p, byte %x\n", p, t, t ? *(unsigned char *)IOSurfaceGetBaseAddress(t) : 0);
    bad |= !t;
    CFDictionaryRef e =
        CFDictionaryCreate(0, 0, 0, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    const void *k2[] = {kCVPixelBufferIOSurfacePropertiesKey}, *v2[] = {e};
    CFDictionaryRef o =
        CFDictionaryCreate(0, k2, v2, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CVPixelBufferRef b = 0;
    int r = CVPixelBufferCreate(0, 640, 360, kCVPixelFormatType_32BGRA, o, &b);
    printf("CVPixelBufferCreate: %d %p surface %p\n", r, b, b ? CVPixelBufferGetIOSurface(b) : 0);
    return bad | (r || !CVPixelBufferGetIOSurface(b));
}
