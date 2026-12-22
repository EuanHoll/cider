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
