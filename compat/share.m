// Sharing: what the Mac offers (Messages, AirDrop, ...) does not exist here, so the list has what works everywhere:
// copy and e-mail.
#import "sow.h"
#import <objc/runtime.h>

// Of the first item with an address, else the text; Safari's own item for the page in front has a shareItemURL
static NSString *linkOf(NSArray *items) {
    NSString *text = nil;
    for (id i in items) {
        id v = [i respondsToSelector:@selector(shareItemURL)]      ? [i performSelector:@selector(shareItemURL)]
               : [i respondsToSelector:@selector(activityItemURL)] ? [i performSelector:@selector(activityItemURL)]
               : [i respondsToSelector:@selector(item)]            ? [i performSelector:@selector(item)]
                                                                   : i;
        if ([v isKindOfClass:[NSURL class]]) return [v absoluteString];
        if ([v isKindOfClass:[NSAttributedString class]]) v = [v string];
        if ([v isKindOfClass:[NSString class]] && !text) text = v;
    }
    return text;
}

static NSSharingService *service(NSString *title, void (^does)(void)) {
    return [[[NSSharingService alloc] initWithTitle:title image:nil alternateImage:nil handler:does] autorelease];
}

static NSArray *services(id self, SEL s, NSArray *items) {
    NSString *link = linkOf(items);
    if (!link.length) return @[];
    BOOL url = [link rangeOfString:@"://"].length > 0;
    return @[
        service(url ? @"Copy Link" : @"Copy",
                ^{
                    NSPasteboard *p = [NSPasteboard generalPasteboard];
                    [p clearContents];
                    [p setString:link forType:NSPasteboardTypeString];
                }),
        service(
            @"Email…",
            ^{
                NSMutableCharacterSet *c = [[[NSCharacterSet alphanumericCharacterSet] mutableCopy] autorelease];
                [c formIntersectionWithCharacterSet:[NSCharacterSet characterSetWithRange:NSMakeRange(0, 128)]];
                [c addCharactersInString:@"-._~"];
                [[NSWorkspace sharedWorkspace]
                    openURL:[NSURL URLWithString:[@"mailto:?body="
                                                     stringByAppendingString:
                                                         [link stringByAddingPercentEncodingWithAllowedCharacters:c]]]];
            })
    ];
}

static int shared;
static void (*old_perform)(id, SEL, NSArray *);

static void perform(id self, SEL s, NSArray *items) {
    shared++;
    old_perform(self, s, items);
}

// WebKit's navigator.share(). A page gets no second list before it has heard how the first one ended, so closing it
// is reported too.
static void showPopover(NSSharingServicePicker *self, SEL s, NSRect r, NSView *v, NSRectEdge edge, id completion) {
    int before = shared;
    __block id seen = nil;
    seen = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSMenuDidEndTrackingNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *n) {
                    if (!seen) return;
                    [[NSNotificationCenter defaultCenter] removeObserver:seen];
                    seen = nil;
                    dispatch_after(dispatch_time(0, 3e8), dispatch_get_main_queue(), ^{
                        if (shared == before && [self.delegate respondsToSelector:@selector(sharingServicePicker:
                                                                                         didChooseSharingService:)])
                            [self.delegate sharingServicePicker:self didChooseSharingService:nil];
                    });
                }];
    [self showRelativeToRect:r ofView:v preferredEdge:edge];
}

static void hide(id self, SEL s) {}

// Safari adds entries of its own (bookmark, reading list) in a newer form of the delegate's question.
@interface NSObject (SOWPicker)
- (NSArray *)sharingServicePicker:(id)p
          sharingServicesForItems:(NSArray *)i
                             mask:(NSUInteger)m
          proposedSharingServices:(NSArray *)s;
@end
static NSArray *(*old_list)(id, SEL);

static NSArray *list(NSSharingServicePicker *self, SEL s) {
    NSArray *had = old_list(self, s);
    id d = self.delegate;
    if (![d respondsToSelector:@selector(sharingServicePicker:sharingServicesForItems:mask:proposedSharingServices:)])
        return had;
    // Ours come back without a name, wrapped in one of Safari's: the originals follow instead
    NSMutableArray *all = [NSMutableArray array];
    Class own = objc_getClass("BrowserSharingService");
    for (NSSharingService *n in [d sharingServicePicker:self
                                sharingServicesForItems:objc_getAssociatedObject(self, &old_list) ?: @[]
                                                   mask:NSUIntegerMax
                                proposedSharingServices:had]) {
        // There is no Dock
        if ([n isKindOfClass:own] && n.title.length && [n.title rangeOfString:@"Dock"].location == NSNotFound)
            [all addObject:n];
    }
    [all addObjectsFromArray:had];
    return all;
}

static id (*old_init)(id, SEL, NSArray *);

static id init(id self, SEL s, NSArray *items) {
    if ((self = old_init(self, s, items))) objc_setAssociatedObject(self, &old_list, items, OBJC_ASSOCIATION_RETAIN);
    return self;
}

__attribute__((constructor)) static void SOWInstallShare(void) {
    Class c = objc_getClass("NSSharingServicePicker");
    if (!c) return;
    class_addMethod(c, sel_registerName("showPopoverRelativeToRect:ofView:preferredEdge:completion:"), (IMP)showPopover,
                    "v@:{CGRect={CGPoint=dd}{CGSize=dd}}@Q@?");
    class_addMethod(c, sel_registerName("hide"), (IMP)hide, "v@:");
    Method l = class_getInstanceMethod(c, sel_registerName("_servicesToList")),
           i = class_getInstanceMethod(c, @selector(initWithItems:));
    if (l && i) {
        old_list = (void *)method_setImplementation(l, (IMP)list);
        old_init = (void *)method_setImplementation(i, (IMP)init);
    }
    Method m = class_getClassMethod(objc_getClass("NSSharingService"), @selector(sharingServicesForItems:));
    if (m) method_setImplementation(m, (IMP)services);
    m = class_getInstanceMethod(objc_getClass("NSSharingService"), @selector(performWithItems:));
    if (m) old_perform = (void *)method_setImplementation(m, (IMP)perform);
}
