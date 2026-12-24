// Core Animation's transactions: what WebKit and Safari ask of them.
#import "sow.h"

// WebKit waits for the end of the next layer transaction with a handler. On a Mac one always follows; here nothing
// may change for a second or two, and the handler waited as long. So adding one starts a transaction, which ends with
// this turn of the run loop.
static void (*old_addHandler)(id, SEL, id, unsigned);

static void addHandler(id self, SEL s, id handler, unsigned phase) {
    old_addHandler(self, s, handler, phase);
    [(Class)self setValue:@YES forKey:@"SOWCommit"];
}

// Darling has no +currentPhase, and the 0 it then gives means "about to lay out": the tab bar waited for that to pass
// and never showed new tabs and titles. ~0 means that no commit is running.
static unsigned currentPhase(id self, SEL s) { return ~0u; }

__attribute__((constructor)) static void installCommit(void) {
    Class c = objc_getClass("CATransaction");
    if (!c) return;
    Method m = class_getClassMethod(c, sel_registerName("addCommitHandler:forPhase:"));
    if (m) old_addHandler = (void *)method_setImplementation(m, (IMP)addHandler);
    class_addMethod(object_getClass(c), sel_registerName("currentPhase"), (IMP)currentPhase, "I16@0:8");
}
