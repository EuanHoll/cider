// The fonts that web pages bring along. WebKit lets Apple's FontParser read them: a list of the faces in the data,
// each face's name, and its data as CoreText takes it. Darling has no FontParser, so every such font was refused and
// pages showed a stand-in. Here FreeType, which Darling's CoreText reads fonts with, looks at the data; it
// understands the packed forms (WOFF, WOFF2) by itself.
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <sys/mman.h>
extern CFArrayRef CTFontManagerCreateFontDescriptorsFromData(CFDataRef);

@interface SOWWebFont : NSObject {
@public
    NSData *data;
    NSString *name;
}
@end

@implementation SOWWebFont

- (void)dealloc {
    [data release];
    [name release];
    [super dealloc];
}

@end

static CFArrayRef faces(CFDataRef data) {
    if (!data || CFDataGetLength(data) < 12) return NULL;
    NSArray *found = [(id)CTFontManagerCreateFontDescriptorsFromData(data) autorelease];
    if (!found.count) return NULL;
    NSMutableArray *r = [NSMutableArray new];
    for (id d in found) {
        SOWWebFont *f = [[SOWWebFont new] autorelease];
        f->data = [(NSData *)data retain];
        f->name = (id)CTFontDescriptorCopyAttribute((CTFontDescriptorRef)d, kCTFontNameAttribute);
        [r addObject:f];
    }
    return (CFArrayRef)r;
}

static CFStringRef nameOf(SOWWebFont *f) { return f ? (CFStringRef)[f->name copy] : NULL; }

static CFDataRef dataOf(SOWWebFont *f) { return f ? (CFDataRef)[f->data retain] : NULL; }

// The empty stand-ins for these functions are in a library that only WebKit's processes load, so they cannot be named
// here: a jump is written over them.
__attribute__((constructor)) static void install(void) {
    static const struct {
        const char *name;
        void *to;
    } all[] = {{"FPFontCreateFontsFromData", faces},
               {"FPFontCreateMemorySafeFontsFromData", faces},
               {"FPFontCopySFNTData", dataOf},
               {"FPFontCopyPostScriptName", nameOf}};

    for (int i = 0; i < 4; i++) {
        unsigned char *f = dlsym(RTLD_DEFAULT, all[i].name);
        if (!f) continue;
        uintptr_t a = (uintptr_t)f & ~4095ul, e = ((uintptr_t)f + 14 + 4095) & ~4095ul;
        if (mprotect((void *)a, e - a, PROT_READ | PROT_WRITE)) {
            perror("[gap] web fonts");
            return;
        }
        static const unsigned char jump[6] = {0xff, 0x25};
        memcpy(f, jump, 6);
        memcpy(f + 6, &all[i].to, 8);
        mprotect((void *)a, e - a, PROT_READ | PROT_EXEC);
    }
}
