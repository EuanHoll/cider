// For tests only (stream.py puts it into Safari with DYLD_INSERT_LIBRARIES): runs the scripts that the test leaves in
// /private/tmp/<PROBE> as ask-<n>.js in the front page, as if the user had clicked there, and leaves the answer as
// answer-<n>.json. A script is the body of an async function. One that begins with "//menu " names a command of
// Safari's own menus instead, "//menu Develop|User Agent|...": it is chosen as a click would, and the answer is its
// menu's list with marks. "//page text" as the first line: in the page whose address has this text, in whichever
// window it is.
#import <Foundation/Foundation.h>
#include <objc/message.h>

@interface NSObject (Probe)
+ (id)sharedApplication;
- (NSArray *)orderedWindows;
- (NSArray *)windows;
- (id)contentView;
- (NSArray *)subviews;
- (BOOL)isHiddenOrHasHiddenAncestor;
+ (id)pageWorld;
- (NSURL *)URL;
- (BOOL)isVisible;
- (id)mainMenu;
- (id)submenu;
- (NSArray *)itemArray;
- (NSString *)title;
- (void)_updateWithoutSubmenus;
- (BOOL)isEnabled;
- (long)state;
- (void)performActionForItemAtIndex:(long)i;
- (void)callAsyncJavaScript:(NSString *)s
                  arguments:(NSDictionary *)a
                    inFrame:(id)f
             inContentWorld:(id)w
          completionHandler:(void (^)(id, NSError *))done;
@end
static NSString *wanted;

static id page(id view) {
    if ([view isKindOfClass:NSClassFromString(@"WKWebView")] && ![view isHiddenOrHasHiddenAncestor] && [view URL] &&
        (!wanted || [[[view URL] absoluteString] rangeOfString:wanted].length))
        return view;
    for (id v in [view subviews]) {
        id p = page(v);
        if (p) return p;
    }
    return nil;
}

static NSArray *choose(NSString *path) {
    id m = [[NSClassFromString(@"NSApplication") sharedApplication] mainMenu], at = nil;
    long n = 0;
    NSArray *names = [path componentsSeparatedByString:@"|"];
    for (NSString *name in names) {
        if (at) m = [at submenu];
        at = nil;
        [m _updateWithoutSubmenus];
        n = 0;
        for (id i in [m itemArray]) {
            if ([[i title] isEqual:name]) {
                at = i;
                break;
            }
            n++;
        }
        if (!at) break;
    }
    if (at && [at isEnabled] && ![at submenu]) {
        [m performActionForItemAtIndex:n];
        [m _updateWithoutSubmenus];
    }
    NSMutableArray *all = [NSMutableArray array];
    for (id i in [m itemArray]) {
        [all addObject:[NSString stringWithFormat:@"%s%@%s", [i state] ? "* " : "", [i title],
                                                  [i isEnabled] ? "" : " (off)"]];
    }
    return all;
}

static const char *box = "."; // each test has its own, so that several can run at the same time

static void look(int next) {
    NSString *ask = [NSString stringWithFormat:@"/private/tmp/%s/ask-%d.js", box, next],
             *answer = [NSString stringWithFormat:@"/private/tmp/%s/answer-%d.json", box, next],
             *s = [NSString stringWithContentsOfFile:ask encoding:NSUTF8StringEncoding error:nil];
    void (^again)(int) = ^(int n) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ look(n); });
    };
    if (!s) {
        again(next);
        return;
    }
    void (^say)(id, NSString *) = ^(id r, NSString *e) {
        NSData *d = [NSJSONSerialization dataWithJSONObject:e ? @{@"error" : e} : @{@"value" : r ?: NSNull.null}
                                                    options:0
                                                      error:nil]
                        ?: [@"{\"error\":\"the answer is not JSON\"}" dataUsingEncoding:NSUTF8StringEncoding];
        [d writeToFile:answer atomically:YES];
    };
    if ([s hasPrefix:@"//menu "]) {
        @try {
            say(choose([s substringFromIndex:7]), nil);
        } @catch (NSException *x) {
            say(nil, x.reason);
        }
        again(next + 1);
        return;
    }
    wanted = [s hasPrefix:@"//page "]
                 ? [[[s substringFromIndex:7] componentsSeparatedByString:@"\n"][0]
                       stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
                 : nil;
    id p = nil;
    id app = [NSClassFromString(@"NSApplication") sharedApplication];
    for (id w in [[app orderedWindows] arrayByAddingObjectsFromArray:[app windows]])
        if ([w isVisible] && (p = page([w contentView]))) break;
    if (!p) {
        say(nil, @"no page");
    } else {
        @try {
            [p callAsyncJavaScript:s
                         arguments:nil
                           inFrame:nil
                    inContentWorld:[NSClassFromString(@"WKContentWorld") pageWorld]
                 completionHandler:^(id r, NSError *e) {
                     say(r, e ? [NSString stringWithFormat:@"%@ %@", e.localizedDescription,
                                                           e.userInfo[@"WKJavaScriptExceptionMessage"]]
                              : nil);
                 }];
        } @catch (NSException *x) {
            say(nil, x.reason);
        }
    }
    again(next + 1);
}

__attribute__((constructor)) static void start(void) {
    if (getenv("PROBE")) box = getenv("PROBE");
    if (NSClassFromString(@"BrowserApplication") || [NSProcessInfo.processInfo.processName hasPrefix:@"Safari"])
        dispatch_async(dispatch_get_main_queue(), ^{ look(1); });
}
