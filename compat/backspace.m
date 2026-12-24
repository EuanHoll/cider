// The commands for keys. A Mac's Backspace key sends the character 0x7f. Darling's table has it as 0x08, so web
// pages, which ask that table, never deleted anything. The same table has Command and Option the wrong way round for
// the arrows and lacks others. The ones below are the Mac's, except that Home and End stay in their line, as Windows'
// users expect.
#import "sow.h"

@interface NSObject (SOWBinding)
+ (id)keyBindingWithString:(NSString *)t modifierMask:(int)m selectorNames:(NSArray *)names;
- (NSArray *)selectorNames;
@end
static id (*old_binding)(id, SEL, NSString *, unsigned);

static id binding(id self, SEL s, NSString *t, unsigned flags) {
    if (t.length != 1) return old_binding(self, s, t, flags);
    unichar c = [t characterAtIndex:0];
    if (c == 0x7f) {
        c = 8;
        t = @"\b";
    }

    enum { shift = NSEventModifierFlagShift, option = NSEventModifierFlagOption, command = NSEventModifierFlagCommand };

    static const struct {
        unichar c;
        unsigned flags;
        const char *name;
    } ours[] = {
        {NSLeftArrowFunctionKey, option, "moveWordBackward:"},
        {NSRightArrowFunctionKey, option, "moveWordForward:"},
        {NSLeftArrowFunctionKey, command, "moveToBeginningOfLine:"},
        {NSRightArrowFunctionKey, command, "moveToEndOfLine:"},
        {NSUpArrowFunctionKey, command, "moveToBeginningOfDocument:"},
        {NSDownArrowFunctionKey, command, "moveToEndOfDocument:"},
        {NSUpArrowFunctionKey, option, "moveToBeginningOfParagraph:"},
        {NSDownArrowFunctionKey, option, "moveToEndOfParagraph:"},
        {NSHomeFunctionKey, shift, "moveToBeginningOfLine:"},
        {NSEndFunctionKey, shift, "moveToEndOfLine:"},
        {NSHomeFunctionKey, 0, "moveToBeginningOfLine:"},
        {NSEndFunctionKey, 0, "moveToEndOfLine:"},
        {NSDeleteFunctionKey, option, "deleteWordForward:"},
        {8, command, "deleteToBeginningOfLine:"},
        {8, shift, "deleteBackward:"},
        {NSDeleteFunctionKey, shift, "deleteForward:"},
    };

    static id made[2][sizeof ours / sizeof *ours];
    unsigned f = flags & NSEventModifierFlagDeviceIndependentFlagsMask &
                 ~(NSEventModifierFlagNumericPad | NSEventModifierFlagFunction | NSEventModifierFlagCapsLock);
    for (unsigned i = 0; i < sizeof ours / sizeof *ours; i++) {
        if (ours[i].c == c) {
            BOOL moves = !strncmp(ours[i].name, "move", 4), selects = moves && f & shift;
            if ((ours[i].flags | (selects ? shift : 0)) != f) continue;
            if (!made[selects][i]) {
                NSString *n = @(ours[i].name);
                if (selects) n = [[n substringToIndex:n.length - 1] stringByAppendingString:@"AndModifySelection:"];
                made[selects][i] = [[objc_getClass("NSKeyboardBinding") keyBindingWithString:t
                                                                                modifierMask:f
                                                                               selectorNames:@[ n ]] retain];
            }
            return made[selects][i];
        }
    }
    return old_binding(self, s, t, flags);
}

// Darling's text input leaves every key with Command alone. On a Mac the arrows and Backspace with it are commands
// like the others.
@interface NSObject (SOWInput)
+ (id)defaultKeyBindingManager;
- (id)keyBindingWithString:(NSString *)t modifierFlags:(unsigned)f;
- (id)client;
@end
static BOOL (*old_event)(id, SEL, NSEvent *);

static BOOL event(id self, SEL s, NSEvent *e) {
    if (e.type != NSEventTypeKeyDown || !(e.modifierFlags & NSEventModifierFlagCommand) ||
        e.charactersIgnoringModifiers.length != 1)
        return old_event(self, s, e);
    unichar c = [e.charactersIgnoringModifiers characterAtIndex:0];
    id client = [self client];
    if (c != 0x7f && c != 8 && (c < NSUpArrowFunctionKey || c > NSRightArrowFunctionKey) ||
        ![client respondsToSelector:@selector(doCommandBySelector:)])
        return NO;
    NSArray *names = [[[objc_getClass("NSKeyboardBindingManager") defaultKeyBindingManager]
        keyBindingWithString:e.charactersIgnoringModifiers
               modifierFlags:(unsigned)e.modifierFlags] selectorNames];
    for (NSString *n in names)
        [client doCommandBySelector:NSSelectorFromString(n)];
    return names != nil;
}

__attribute__((constructor)) static void install(void) {
    Method m = class_getInstanceMethod(objc_getClass("NSKeyboardBindingManager"),
                                       sel_registerName("keyBindingWithString:modifierFlags:"));
    if (m) old_binding = (void *)method_setImplementation(m, (IMP)binding);
    m = class_getInstanceMethod(objc_getClass("NSTextInputContext"), sel_registerName("handleEvent:"));
    if (m) old_event = (void *)method_setImplementation(m, (IMP)event);
}
