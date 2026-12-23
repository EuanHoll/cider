// Mistakes in Darling's SwiftUI, corrected from outside.

// HierarchicalShapeStyleModifier.apply asks itself, not its base, for a primary style, without end (anything.secondary crashes).
// base is the modifier's first field, so the question is passed on by naming the base's type and conformance, which are
// the two generic arguments in the modifier's metadata.
extern void primaryStyle(void) __asm__("_$s7SwiftUI10ShapeStylePAAE07primaryD02inAA03AnycD0VSgAA17EnvironmentValuesV_tF");
void sowPrimaryStyle(void);
__asm__(".text\n.globl _sowPrimaryStyle\n_sowPrimaryStyle:\n"
        "1: movq _$s7SwiftUI30HierarchicalShapeStyleModifierVMn@GOTPCREL(%rip), %rax\n"
        "cmpq $0x200, (%rsi)\n jne 2f\n" // a struct
        "cmpq %rax, 8(%rsi)\n jne 2f\n"
        "movq 24(%rsi), %rdx\n movq 16(%rsi), %rsi\n jmp 1b\n"
        "2: jmp _$s7SwiftUI10ShapeStylePAAE07primaryD02inAA03AnycD0VSgAA17EnvironmentValuesV_tF\n");
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *n, *o; } iPrimaryStyle = { (void *)sowPrimaryStyle, (void *)primaryStyle };

// Darling's attribute graph never sets its counters, so they hold whatever was in memory; SwiftUI crashes if that is large.
#include <stdint.h>
extern uint64_t OAGGraphGetCounter(const void *graph, uint32_t which) __attribute__((weak_import));
static uint64_t graphCounter(const void *graph, uint32_t which) {
    if (which == 4 || which == 5) return (uintptr_t)graph >> 4; // identities
    return which == 6 || which == 7 ? OAGGraphGetCounter(graph, which) : 0; // whether this thread is updating is worked out
}
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *n, *o; } iCounter = { (void *)graphCounter, (void *)OAGGraphGetCounter };

// Image(systemName:): Darling's SwiftUI has no symbols and draws a grey square. AppKit's have been drawn in symbols.m, so make it Image(nsImage:).
#import <AppKit/AppKit.h>
#include <dlfcn.h>
extern void *namedImage(uintptr_t a, void *b) __asm__("_$s7SwiftUI5ImageV10systemNameACSS_tcfC"); // the two words of a Swift string
extern void *internalImage(uintptr_t a, void *b) __asm__("_$s7SwiftUI5ImageV19_internalSystemNameACSS_tcfC");
extern void *variableImage(uintptr_t a, void *b, uint64_t v, uint8_t none) __asm__("_$s7SwiftUI5ImageV10systemName13variableValueACSS_SdSgtcfC");
extern void *imageOfNSImage(NSImage *i) __asm__("_$s7SwiftUI5ImageV02nsC0ACSo7NSImageC_tcfC"); // takes over a reference
extern void swift_bridgeObjectRelease(void *);
// Darling's SwiftUI cannot colour a template image with a Material yet (it stops the app), so the symbol comes coloured.
static NSImage *coloured(NSImage *i) {
    if (!i.isTemplate) return i;
    NSSize z = i.size; NSRect r = { { 0, 0 }, z }; NSImage *o = [[[NSImage alloc] initWithSize:z] autorelease];
    [o lockFocus]; [i drawInRect:r fromRect:NSZeroRect operation:NSCompositeSourceOver fraction:1];
    [[NSColor secondaryLabelColor] set]; NSRectFillUsingOperation(r, NSCompositeSourceAtop); [o unlockFocus];
    [o setTemplate:NO]; return o;
}
static NSImage *symbol(uintptr_t a, void *b) {
    static NSString *(*bridge)(uintptr_t, void *); if (!bridge) bridge = dlsym(RTLD_DEFAULT, "$sSS10FoundationE19_bridgeToObjectiveCSo8NSStringCyF");
    NSString *n = bridge ? [bridge(a, b) autorelease] : nil; NSImage *i = n ? [NSImage imageWithSystemSymbolName:n accessibilityDescription:nil] : nil;
    if (i) swift_bridgeObjectRelease(b); // the functions below own their string
    return [coloured(i) retain];
}
static void *sowNamedImage(uintptr_t a, void *b) { NSImage *i = symbol(a, b); return i ? imageOfNSImage(i) : namedImage(a, b); }
static void *sowInternalImage(uintptr_t a, void *b) { NSImage *i = symbol(a, b); return i ? imageOfNSImage(i) : internalImage(a, b); }
static void *sowVariableImage(uintptr_t a, void *b, uint64_t v, uint8_t none) { NSImage *i = symbol(a, b); return i ? imageOfNSImage(i) : variableImage(a, b, v, none); }
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *n, *o; } iImages[] = {
    { (void *)sowNamedImage, (void *)namedImage }, { (void *)sowInternalImage, (void *)internalImage }, { (void *)sowVariableImage, (void *)variableImage } };
