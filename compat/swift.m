// Safari's SwiftUI views may use SwiftUI features newer than Darling's. Swift then cannot work out the type of the
// view's body and aborts. Here such a view is drawn as an EmptyView instead (and a view modifier as an
// EmptyModifier).
#include "interpose.h"
#include <dlfcn.h>
#include <libunwind.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <os/lock.h>
#include <setjmp.h>
#include <stdlib.h>
#include "sow.h"

// While a check runs on this thread, abort() returns to the check.
static __thread jmp_buf *guard;

// Darling's frameworks end the program in functions they don't have. Those return nothing (0) to whoever called them
// instead, as other missing functions do.
static void leave(void) {
    unw_context_t here;
    unw_cursor_t c;
    if (unw_getcontext(&here) || unw_init_local(&c, &here)) return;
    Dl_info from = {0};
    int inside = 0;
    for (int i = 0; i < 8 && unw_step(&c) > 0; i++) {
        unw_word_t at = 0;
        Dl_info d;
        unw_get_reg(&c, UNW_REG_IP, &at);
        if (!dladdr((void *)(at - 1), &d) || !d.dli_fname) return;
        if (!inside) {
            if (strstr(d.dli_fname, "libsafari_compat")) continue;
            if (!strstr(d.dli_fname, "/CoreText.framework/") && !strstr(d.dli_fname, "/CoreGraphics.framework/") &&
                !strstr(d.dli_fname, "/AppKit.framework/") && !strstr(d.dli_fname, "/QuartzCore.framework/"))
                return;
            from = d;
            inside = 1;
            continue;
        }
        if (d.dli_fbase == from.dli_fbase) {
            if (++inside > 3) return;
            from = d;
            continue;
        }
        fprintf(stderr, "[gap] %s would have ended the program\n", from.dli_sname ?: "a function");
        unw_set_reg(&c, UNW_X86_64_RAX, 0);
        __asm__ volatile("xorps %%xmm0, %%xmm0" ::: "xmm0");
        unw_resume(&c);
        return;
    }
}

static void sow_abort(void) {
    if (guard) longjmp(*guard, 1);
    leave();
    abort();
    __builtin_unreachable();
}

INTERPOSE(sow_abort, abort);

// Types that mention something Darling lacks: use an empty tuple, which takes no space, in place of the whole type.
extern char emptyTuple[] __asm__("_$sytWV");

static const void *emptyType(const void *name, size_t length) {
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static CFMutableDictionaryRef known;
    os_unfair_lock_lock(&lock);
    if (!known) known = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    const void **t = (const void **)CFDictionaryGetValue(known, name);
    if (!t) {
        t = calloc(8, 8);
        t[0] = emptyTuple;
        t[1] = (void *)0x301;
        CFDictionarySetValue(known, name, t);
        Dl_info i = {0};
        dladdr(name, &i);
        fprintf(stderr, "[swift] unknown type %s\n", i.dli_sname ?: "?");
    }
    os_unfair_lock_unlock(&lock);
    return t + 1;
}

#define SWIFT __attribute__((swiftcall))
#define TYPE_LOOKUP(name, params, args)          \
    extern SWIFT const void *name params;        \
    static SWIFT const void *sow_##name params { \
        jmp_buf here, *outer = guard;            \
        const void *volatile r = NULL;           \
        if (!setjmp(here)) {                     \
            guard = &here;                       \
            r = name args;                       \
        }                                        \
        guard = outer;                           \
        return r ?: emptyType(text, length);     \
    }                                            \
    INTERPOSE(sow_##name, name);
TYPE_LOOKUP(swift_getTypeByMangledNameInContext,
            (const char *text, size_t length, const void *context, const void *const *arguments),
            (text, length, context, arguments))
TYPE_LOOKUP(swift_getTypeByMangledNameInContext2,
            (const char *text, size_t length, const void *context, const void *const *arguments),
            (text, length, context, arguments))
TYPE_LOOKUP(swift_getTypeByMangledNameInContextInMetadataState,
            (size_t state, const char *text, size_t length, const void *context, const void *const *arguments),
            (state, text, length, context, arguments))
TYPE_LOOKUP(swift_getTypeByMangledNameInContextInMetadataState2,
            (size_t state, const char *text, size_t length, const void *context, const void *const *arguments),
            (state, text, length, context, arguments))

struct regs {
    uint64_t rax, rdi, rsi, rdx, rcx, r8, r9, r10, r11, r12, r13, r14;
};

extern const void *swift_getAssociatedTypeWitness(uint64_t request, const void *table, const void *type,
                                                  const void *base, const void *requirement);

struct name {
    const char *text;
    uint64_t length;
};
extern struct name swift_getTypeName(const void *type, bool qualified);
extern char viewBase[] __asm__("_$s7SwiftUI4ViewTL"), viewBody[] __asm__("_$s4Body7SwiftUI4ViewPTl");
extern char modBase[] __asm__("_$s7SwiftUI12ViewModifierTL"), modBody[] __asm__("_$s4Body7SwiftUI12ViewModifierPTl");

static bool bodyResolves(const void *type, const void *table, bool modifier) {
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static CFMutableDictionaryRef known;
    os_unfair_lock_lock(&lock);
    if (!known) known = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    const void *v = CFDictionaryGetValue(known, table);
    os_unfair_lock_unlock(&lock);
    if (v) return v == (void *)1;
    jmp_buf here, *outer = guard;
    volatile bool ok = false;
    if (!setjmp(here)) {
        guard = &here;
        ok = swift_getAssociatedTypeWitness(0, table, type, modifier ? modBase : viewBase,
                                            modifier ? modBody : viewBody) != NULL;
    }
    guard = outer;
    os_unfair_lock_lock(&lock);
    CFDictionarySetValue(known, table, ok ? (void *)1 : (void *)2);
    os_unfair_lock_unlock(&lock);
    if (!ok) {
        struct name n = swift_getTypeName(type, true);
        fprintf(stderr, "[swiftui] no body type for %s %.*s; drawing it empty\n", modifier ? "modifier" : "view",
                (int)n.length, n.text);
    }
    return ok;
}

// The type is in r13 and also in an argument register; its conformance table is in the argument register after that.
__attribute__((used)) static int sow_check(struct regs *r, int which) {
    const uint64_t a[] = {r->rdi, r->rsi, r->rdx, r->rcx, r->r8, r->r9};
    for (int i = 4; i >= 0; i--)
        if (a[i] == r->r13) return bodyResolves((void *)r->r13, (void *)a[i + 1], which >= 3);
    return 1;
}

// Swift's calling convention passes the result address in rax and self in r13, so the wrappers are written in
// assembly: save every argument register, ask sow_check, restore, and jump to the real or the empty function.
#define WRAP(name, index, real, empty)                                                                               \
    extern void real_##name(void) __asm__("_" real);                                                                 \
    extern void empty_##name(void) __asm__("_" empty);                                                               \
    extern void name(void);                                                                                          \
    __asm__(".text\n.p2align 4\n.globl _" #name "\n_" #name ":\n"                                                    \
            "push %rbp\nmov %rsp,%rbp\npush %r14\npush %r13\npush %r12\npush %r11\npush %r10\npush %r9\npush "       \
            "%r8\npush %rcx\npush %rdx\npush %rsi\npush %rdi\npush %rax\n"                                           \
            "mov %rsp,%rdi\nmov $" #index ",%esi\ncall _sow_check\ntest %eax,%eax\n"                                 \
            "pop %rax\npop %rdi\npop %rsi\npop %rdx\npop %rcx\npop %r8\npop %r9\npop %r10\npop %r11\npop %r12\npop " \
            "%r13\npop %r14\npop %rbp\n"                                                                             \
            "je 1f\njmp *_real_ptr_" #name "(%rip)\n1: jmp *_empty_ptr_" #name "(%rip)\n");                          \
    __attribute__((used)) void *real_ptr_##name = (void *)real_##name, *empty_ptr_##name = (void *)empty_##name;     \
    INTERPOSE(name, real_##name)
#define V "$s7SwiftUI4ViewPAAE"
#define E "$s7SwiftUI9EmptyViewV"
#define M "$s7SwiftUI12ViewModifierPAAE"
#define EM "$s7SwiftUI13EmptyModifierV"
WRAP(sow_makeView, 0, V "05_makeC04view6inputsAA01_C7OutputsVAA11_GraphValueVyxG_AA01_C6InputsVtFZ",
     E "05_makeD04view6inputsAA01_D7OutputsVAA11_GraphValueVyACG_AA01_D6InputsVtFZ");
WRAP(sow_makeViewList, 1, V "05_makeC4List4view6inputsAA01_cE7OutputsVAA11_GraphValueVyxG_AA01_cE6InputsVtFZ",
     E "05_makeD4List4view6inputsAA01_dF7OutputsVAA11_GraphValueVyACG_AA01_dF6InputsVtFZ");
WRAP(sow_viewListCount, 2, V "14_viewListCount6inputsSiSgAA01_ceF6InputsV_tFZ",
     E "14_viewListCount6inputsSiSgAA01_dfG6InputsV_tFZ");
WRAP(sow_modMakeView, 3,
     M "05_makeC08modifier6inputs4bodyAA01_C7OutputsVAA11_GraphValueVyxG_AA01_C6InputsVAiA01_J0V_ANtctFZ",
     EM "9_makeView8modifier6inputs4bodyAA01_F7OutputsVAA11_GraphValueVyACG_AA01_F6InputsVAiA01_K0V_ANtctFZ");
WRAP(sow_modMakeViewList, 4,
     M "05_makeC4List8modifier6inputs4bodyAA01_cF7OutputsVAA11_GraphValueVyxG_AA01_cF6InputsVAiA01_K0V_ANtctFZ",
     EM "13_makeViewList8modifier6inputs4bodyAA01_fG7OutputsVAA11_GraphValueVyACG_AA01_fG6InputsVAiA01_L0V_ANtctFZ");
WRAP(sow_modViewListCount, 5, M "14_viewListCount6inputs4bodySiSgAA01_cfG6InputsV_AgIXEtFZ",
     EM "14_viewListCount6inputs4bodySiSgAA05_ViewfG6InputsV_AgIXEtFZ");

// Swift asserts that code for a serial queue runs on that queue. Darling's Swift overlay for Dispatch cannot tell,
// and fails the assertion. Safari only asks this as a sanity check, so for dispatch queues the answer is yes.
static bool isQueue(id executor) {
    static Class queue;
    if (!queue) queue = objc_getClass("OS_dispatch_queue");
    if (executor && ((uintptr_t)executor & 7) == 0 && executor != (id)dispatch_get_main_queue()) {
        for (Class c = object_getClass(executor); c; c = class_getSuperclass(c))
            if (c == queue) return true;
    }
    return false;
}

extern SWIFT bool swift_task_isCurrentExecutor(id executor, const void *table);
extern SWIFT bool swift_task_isCurrentExecutorWithFlags(id executor, const void *table, uint64_t flags);

static SWIFT bool sow_isCurrentExecutor(id e, const void *table) {
    return isQueue(e) || swift_task_isCurrentExecutor(e, table);
}

static SWIFT bool sow_isCurrentExecutorWithFlags(id e, const void *table, uint64_t flags) {
    return isQueue(e) || swift_task_isCurrentExecutorWithFlags(e, table, flags);
}

INTERPOSE(sow_isCurrentExecutor, swift_task_isCurrentExecutor);
INTERPOSE(sow_isCurrentExecutorWithFlags, swift_task_isCurrentExecutorWithFlags);
