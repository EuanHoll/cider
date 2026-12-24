// Develop > User Agent holds for one tab only. Cider keeps the choice for the site it was made on (Netflix plays its
// films only for Edge on Windows: docs/media.md), so that every tab shows that site as chosen, and other sites see
// Safari. "Default" ends it. Nothing is kept from private windows. Cider makes that choice itself in one case (the
// user asked for it): a site's protected film was refused as Safari, for want of FairPlay. Then the site is shown
// Edge on Windows and the page begins again, once. If that has no film either, the site sees Safari again. A choice
// of the user's for a site, "Default" too, ends this there.
#import "sow.h"
typedef NSInteger WKNavigationActionPolicy; // 0: cancel. Darling's SDK has no WebKit

@interface WKWebpagePreferences : NSObject
@end

@interface WKFrameInfo : NSObject
- (BOOL)isMainFrame;
@end

@interface WKNavigationAction : NSObject
- (NSURLRequest *)request;
- (WKFrameInfo *)targetFrame;
@end

@interface WKWebView : NSView
@property (copy) NSString *customUserAgent;
- (NSURL *)URL;
@end

@interface NSObject (SOWAgent)
- (WKWebView *)webView;
- (BOOL)usesPrivateBrowsing;
- (NSString *)safari_highLevelDomainFromHost;
- (void)_setCustomUserAgent:(NSString *)a;
- (void)setUserAgent:(id)i;
- (void)resetUserAgent:(id)i;
@end

// On a web view: its agent comes from here; the site it was chosen for in a private window
static NSString *const store = @"CiderUserAgents", *const films = @"CiderFilmSites";
static char oursKey, handKey;

static BOOL number(NSString *h) {
    return [h rangeOfString:@":"].length ||
           ![h rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789."].invertedSet]
                .length;
}

static NSString *site(NSURL *u) {
    if (![@[ @"http", @"https" ] containsObject:u.scheme.lowercaseString ?: @""] || !u.host.length) return nil;
    NSString *h = u.host.lowercaseString, *d = nil;
    if (!number(h) && [h respondsToSelector:@selector(safari_highLevelDomainFromHost)])
        d = [h safari_highLevelDomainFromHost];
    return d.length ? d : h;
}

static void put(NSString *name, NSString *site, NSString *value) {
    NSMutableDictionary *all =
        [NSMutableDictionary dictionaryWithDictionary:[NSUserDefaults.standardUserDefaults dictionaryForKey:name]];
    if (value.length)
        all[site] = value;
    else
        [all removeObjectForKey:site];
    [NSUserDefaults.standardUserDefaults setObject:all forKey:name];
}

static NSString *kept(NSString *site) {
    id all = [NSUserDefaults.standardUserDefaults dictionaryForKey:store], a = site ? all[site] : nil;
    return [a isKindOfClass:NSString.class] && [a length] ? a : nil;
}

// ---- the menu's commands: what they set is the user's choice ----
static int choosing;

static void keep(id self, NSString *a) {
    if (getenv("SOW_AGENT"))
        fprintf(stderr, "[agent] set%s: %s\n", choosing ? " by the user" : "", a.UTF8String ?: "-");
    WKWebView *v = [self webView];
    NSString *d = site(v.URL);
    if (!choosing || !d) return;
    if ([self usesPrivateBrowsing]) {
        objc_setAssociatedObject(v, &handKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(v, &oursKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    put(store, d, a);
    put(films, d, @"user");
    objc_setAssociatedObject(v, &oursKey, a.length ? @YES : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void (*old_setAgent)(id, SEL, NSString *);

static void setAgent(id self, SEL s, NSString *a) {
    old_setAgent(self, s, a);
    keep(self, a);
}

static void (*old_setLoading)(id, SEL, NSString *, BOOL);

static void setLoading(id self, SEL s, NSString *a, BOOL reload) {
    keep(self, a);
    old_setLoading(self, s, a, reload);
}

#define COMMAND(name, type)                    \
    static void (*old_##name)(id, SEL, type);  \
    static void name(id self, SEL s, type x) { \
        choosing++;                            \
        @try {                                 \
            old_##name(self, s, x);            \
        } @finally {                           \
            choosing--;                        \
        }                                      \
    }
static void (*old_choose)(id, SEL, id, BOOL);

static void choose(id self, SEL s, id sender, BOOL reload) {
    choosing++;
    @try {
        old_choose(self, s, sender, reload);
    } @finally {
        choosing--;
    }
}

COMMAND(reset, BOOL)
COMMAND(own, id)

// ---- each page that a tab goes to ----
static void (*old_decide)(id, SEL, WKWebView *, WKNavigationAction *, WKWebpagePreferences *,
                          void (^)(WKNavigationActionPolicy, WKWebpagePreferences *));

static void decide(id self, SEL s, WKWebView *v, WKNavigationAction *n, WKWebpagePreferences *p,
                   void (^done)(WKNavigationActionPolicy, WKWebpagePreferences *)) {
    NSURL *u = n.request.URL;
    NSString *d = n.targetFrame.isMainFrame ? site(u) : nil;
    if (!d || [d isEqual:objc_getAssociatedObject(v, &handKey)]) return old_decide(self, s, v, n, p, done);
    old_decide(self, s, v, n, p, ^(WKNavigationActionPolicy to, WKWebpagePreferences *q) {
        if (to) {
            NSString *a = kept(d);
            BOOL ours = objc_getAssociatedObject(v, &oursKey) != nil;
            if (getenv("SOW_AGENT")) {
                fprintf(stderr, "[agent] %s: %s, tab %s%s\n", d.UTF8String, a.UTF8String ?: "-",
                        v.customUserAgent.UTF8String ?: "-", ours ? " (kept)" : "");
            }
            if (a ? ![a isEqual:v.customUserAgent] : ours) {
                v.customUserAgent = a;
                objc_setAssociatedObject(v, &oursKey, a ? @YES : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            // This page's first request was made up before the tab knew
            if (a && [q respondsToSelector:@selector(_setCustomUserAgent:)]) [q _setCustomUserAgent:a];
        }
        done(to, q);
    });
}

// ---- a film that was refused ----
@interface NSObject (SOWFilmTry)
+ (id)worldWithName:(NSString *)n;
- (id)initWithSource:(NSString *)s injectionTime:(NSInteger)t forMainFrameOnly:(BOOL)m inContentWorld:(id)w;
- (void)addUserScript:(id)s;
- (void)addScriptMessageHandler:(id)h contentWorld:(id)w name:(NSString *)n;
- (id)body;
- (id)configuration;
- (id)websiteDataStore;
- (BOOL)isPersistent;
- (id)reload;
@end

// As Safari's own menu has it
static NSString *edge(void) {
    static NSString *a;
    if (a) return a;
    NSBundle *b = [NSBundle bundleForClass:objc_getClass("BrowserDocument")];
    for (NSDictionary *i in [NSArray arrayWithContentsOfFile:[b pathForResource:@"UserAgents" ofType:@"plist"]]) {
        if ([i[@"browser-name"] isEqual:@"Microsoft Edge"] && [i[@"platform"] isEqual:@"Windows"])
            return a = [i[@"user-agent"] copy];
    }
    return nil;
}

@interface SOWFilmTry : NSObject
@end

@implementation SOWFilmTry

- (void)userContentController:(id)c didReceiveScriptMessage:(id)m {
    WKWebView *v = [m webView];
    NSString *d = site(v.URL), *what = [m body],
             *state = d ? [NSUserDefaults.standardUserDefaults dictionaryForKey:films][d] : nil;
    if (!d || ![what isKindOfClass:NSString.class]) return;
    BOOL private = ![[[v configuration] websiteDataStore] isPersistent];
    if (getenv("SOW_AGENT"))
        fprintf(stderr, "[agent] film %s: %s, was %s\n", d.UTF8String, what.UTF8String, state.UTF8String ?: "-");
    if ([what isEqual:@"refused"]) {
        if (state || kept(d) || v.customUserAgent.length || !edge() ||
            [d isEqual:objc_getAssociatedObject(v, &handKey)])
            return;
        if (private) {
            objc_setAssociatedObject(v, &handKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } else {
            put(store, d, edge());
            put(films, d, @"tried");
            objc_setAssociatedObject(v, &oursKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        v.customUserAgent = edge();
        [v reload];
    } else if ([state isEqual:@"tried"]) {
        // The next page sees Safari
        if ([what isEqual:@"played"]) {
            put(films, d, @"plays");
        } else if ([what isEqual:@"failed"]) {
            put(store, d, nil);
            put(films, d, @"no");
        }
    }
}

@end

__asm__(".section __TEXT,__const\n_sow_filmtry: .incbin \"filmtry.js\"\n.byte 0\n.text");
extern const char filmtry[] __asm__("_sow_filmtry");

void sow_film_try(id controller, BOOL fresh) {
    static id world, script, handler;
    Class w = objc_getClass("WKContentWorld");
    if (!w || !objc_getClass("BrowserDocument")) return;
    if (!world) {
        world = [[w worldWithName:@"Cider"] retain];
        script = [[objc_getClass("WKUserScript") alloc] initWithSource:@(filmtry)
                                                         injectionTime:0
                                                      forMainFrameOnly:NO
                                                        inContentWorld:world];
        handler = [SOWFilmTry new];
    }
    [controller addUserScript:script];
    if (fresh) [controller addScriptMessageHandler:handler contentWorld:world name:@"ciderFilm"];
}

// ---- the menu, just before it is seen: nobody asked Safari which entry has the tick ----
@interface NSObject (SOWAgentMenu)
- (BOOL)validate_setUserAgent:(id)i;
- (BOOL)validate_resetUserAgent:(id)i;
@end
static void (*old_seen)(NSMenu *, SEL);

static void seen(NSMenu *self, SEL s) {
    old_seen(self, s);
    id safari = nil;
    for (NSMenuItem *i in self.itemArray) {
        // The place of an own name, as long as there is none
        if (safari && !i.title.length && !i.isSeparatorItem && !i.view) i.hidden = YES;
        BOOL one = i.action == @selector(setUserAgent:), none = i.action == @selector(resetUserAgent:);
        if (!one && !none) continue;
        if (!safari && !(safari = [NSApp targetForAction:i.action])) return;
        if ([i.title hasPrefix:@"(null) "])
            i.title = [@"Safari " stringByAppendingString:[i.title substringFromIndex:7]];
        if (one)
            [safari validate_setUserAgent:i];
        else
            [safari validate_resetUserAgent:i];
        if (getenv("SOW_AGENT")) fprintf(stderr, "[agent] entry %s, ticked %ld\n", i.title.UTF8String, (long)i.state);
    }
}

__attribute__((constructor)) static void install(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!objc_getClass("WebViewController") || !objc_getClass("BrowserDocument") ||
            !objc_getClass("BrowserNavigationDelegate"))
            return;
        REPLACE("WebViewController", "setCustomUserAgent:", setAgent);
        REPLACE("WebViewController", "setCustomUserAgent:reloadPage:", setLoading);
        REPLACE("BrowserDocument", "_setUserAgent:andReload:", choose);
        REPLACE("BrowserDocument", "_resetUserAgentAndReload:", reset);
        REPLACE("BrowserDocument", "setUserDefinedUserAgent:", own);
        REPLACE("NSMenu", "_updateWithoutSubmenus", seen);
        REPLACE("BrowserNavigationDelegate",
                "webView:decidePolicyForNavigationAction:preferences:decisionHandler:", decide);
    });
}
