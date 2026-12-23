// Named fonts in web pages. WebKit asks CoreText for the faces of a family in lower case ("arial"), and wants them to have the
// family it asked for and not to be installed by the user. Darling finds them without regard to case, or a stand-in for a family
// that only macOS has, but then compared the names letter by letter and knows no user-installed fonts, so no page got its fonts.
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#define INTERPOSE(new, old) __attribute__((used, section("__DATA,__interpose"))) static struct { const void *n, *o; } i_##old = { (void *)new, (void *)old }

static CFSetRef copyLess(CFSetRef must) {               // without what the search itself already did
    NSMutableSet *s = [(NSSet *)must mutableCopy];
    for (NSString *k in @[(id)kCTFontFamilyNameAttribute, (id)kCTFontNameAttribute, @"NSCTFontPostScriptNameAttribute", @"NSCTFontUserInstalledAttribute", @"NSCTFontEnabledAttribute", @"NSCTFontFallbackOptionAttribute"]) [s removeObject:k];
    return (CFSetRef)s;
}
static CFArrayRef my_faces(CTFontDescriptorRef d, CFSetRef must) {
    CFSetRef s = copyLess(must); CFArrayRef r = CTFontDescriptorCreateMatchingFontDescriptors(d, s); if (s) CFRelease(s); return r;
}
static CTFontDescriptorRef my_face(CTFontDescriptorRef d, CFSetRef must) {
    CFSetRef s = copyLess(must); CTFontDescriptorRef r = CTFontDescriptorCreateMatchingFontDescriptor(d, s); if (s) CFRelease(s); return r;
}
INTERPOSE(my_faces, CTFontDescriptorCreateMatchingFontDescriptors);
INTERPOSE(my_face, CTFontDescriptorCreateMatchingFontDescriptor);
