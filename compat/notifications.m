// Notifications from pages. On a Mac an agent that starts at login keeps the permissions and shows the messages;
// without it Safari ended when "Allow" was clicked, because the page's question was never answered. This stands in
// for the agent; Windows shows the messages.
#import "sow.h"
#import <objc/runtime.h>
#import <objc/message.h>

@interface SOWNotificationAgent : NSObject {
@public
    id controller;
    NSMutableDictionary *shown;
}
@end

@implementation SOWNotificationAgent

- (void)grantLocalNotificationPermissionAsRemoteNotificationForWebsite:(NSDictionary *)site
                                                     completionHandler:(void (^)(NSString *))done {
    done([[NSUUID UUID] UUIDString]);
}

- (void)identifiersWithDisabledNotificationsForIdentifiers:(id)all completionHandler:(void (^)(NSSet *))done {
    done([NSSet set]);
}

- (void)scheduleLocalNotification:(NSUserNotification *)n forWebsite:(NSString *)site {
    dispatch_async(dispatch_get_main_queue(), ^{
        static long last;
        long number = ++last;
        id w = [NSWorkspace sharedWorkspace];
        SEL show = sel_registerName("_ciderNote:text:number:");
        if (![w respondsToSelector:show]) return;
        if (!shown) {
            shown = [NSMutableDictionary new];
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                     selector:@selector(clicked:)
                                                         name:@"CiderNoteClicked"
                                                       object:nil];
        }
        NSString *text = n.subtitle.length ? [NSString stringWithFormat:@"%@\n%@", n.subtitle, n.informativeText ?: @""]
                                           : n.informativeText;
        if (shown.count > 50) [shown removeAllObjects];
        shown[@(number)] = n;
        ((void (*)(id, SEL, id, id, long))objc_msgSend)(w, show, n.title, text, number);
        [controller performSelector:sel_registerName("centerDidShowUserNotification:") withObject:n];
    });
}

- (void)clicked:(NSNotification *)c {
    NSNumber *number = c.userInfo[@"number"];
    NSUserNotification *n = [[shown[number] retain] autorelease];
    if (!n) return;
    [shown removeObjectForKey:number];
    [NSApp activateIgnoringOtherApps:YES];
    // 1: the contents were clicked, not a button
    Ivar kind = class_getInstanceVariable([n class], "_activationType");
    if (kind) *(NSInteger *)((char *)n + ivar_getOffset(kind)) = 1;
    [controller performSelector:sel_registerName("centerDidActivateUserNotification:") withObject:n];
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)s {
    return [super methodSignatureForSelector:s]
               ?: [objc_getClass("SafariNotificationAgentPrivate") instanceMethodSignatureForSelector:s];
}

// Whatever else it is asked has nothing to report
- (void)forwardInvocation:(NSInvocation *)v {
    NSMethodSignature *m = v.methodSignature;
    NSUInteger last = m.numberOfArguments - 1;
    void (^done)(id, id, id) = nil;
    if (last >= 2 && !strncmp([m getArgumentTypeAtIndex:last], "@?", 2)) {
        [v getArgument:&done atIndex:last];
        if (done) done(nil, nil, nil);
    }
}

@end

static id agent(id self, SEL s) {
    static SOWNotificationAgent *a;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        a = [SOWNotificationAgent new];
        a->controller = self;
    });
    return a;
}

__attribute__((constructor)) static void SOWInstallNotifications(void) {
    Class c = objc_getClass("RemoteNotificationController");
    if (c) class_replaceMethod(c, sel_registerName("_safariNotificationAgentProxy"), (IMP)agent, "@@:");
}
