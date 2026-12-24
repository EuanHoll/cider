// "Hide IP address from trackers" (Settings, Privacy). On a Mac the requests to known trackers go through relays of
// Apple's, which only Apple's own machines may use. Here nothing at all is loaded from them while the box is on, so
// that they do not see the address either: a content rule list made of Safari's own list of known trackers (the one
// of its Privacy Report) is in every web view. PrivacyProxyClient is what Safari asks and tells (of
// NetworkServiceProxy): bit 4 of the traffic is "known trackers". "Reload and Show IP Address" leaves the list out
// for that page.
#import "sow.h"
#import <QuartzCore/QuartzCore.h>
#include <notify.h>
#define SAID(...)                                                                 \
    do {                                                                          \
        if (getenv("SOW_TRACKERLOG")) fprintf(stderr, "[trackers] " __VA_ARGS__); \
    } while (0)

@interface NSObject (SOWTrackers)
+ (id)storeWithURL:(NSURL *)u;
- (void)lookUpContentRuleListForIdentifier:(NSString *)i completionHandler:(void (^)(id, NSError *))b;
- (void)compileContentRuleListForIdentifier:(NSString *)i
                     encodedContentRuleList:(NSString *)s
                          completionHandler:(void (^)(id, NSError *))b;
- (void)getAvailableContentRuleListIdentifiers:(void (^)(NSArray *))b;
- (void)removeContentRuleListForIdentifier:(NSString *)i completionHandler:(void (^)(NSError *))b;
- (void)addContentRuleList:(id)l;
- (void)removeContentRuleList:(id)l;
- (BOOL)_allowPrivacyProxy;
- (void)_setContentRuleListsEnabled:(BOOL)on exceptions:(NSSet *)e;
- (BOOL)_contentBlockersEnabled;
@end

enum { Trackers = 4 };

static NSString *const Kept = @"CiderHideIPAddress", *const Name = @"Known trackers ";

static unsigned long long traffic(void) {
    return [[[NSUserDefaults standardUserDefaults] objectForKey:Kept] unsignedLongLongValue];
}

// ---- the list ----
static NSHashTable *controllers;
static id list, store;
static NSString *identifier;
static BOOL making;

// From who has which of them: a tracker is no stranger on its owner's own pages, which have the address anyway
static NSString *rules(void) {
    NSData *d = [NSData
        dataWithContentsOfFile:[[NSBundle bundleWithIdentifier:@"com.apple.SafariShared"]
                                       ?: [NSBundle bundleForClass:NSClassFromString(
                                                                       @"WBSContentBlockerStatisticsSQLiteStore")]
                                   pathForResource:@"WBSDuckDuckGoTDS"
                                            ofType:@"json"]];
    NSDictionary *all = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
    if (![all isKindOfClass:[NSDictionary class]] || !all.count) return nil;
    NSMutableDictionary *homes = [NSMutableDictionary dictionaryWithDictionary:@{
        @"Google" : @"google.com google.co.uk google.de google.fr google.es google.it google.nl google.ca "
                    @"google.com.au google.co.in google.co.jp google.com.br google.pl youtube.com youtube-nocookie.com "
                    @"blogger.com gmail.com android.com",
        @"Facebook" : @"facebook.com messenger.com whatsapp.com threads.net threads.com meta.com",
        @"Microsoft" : @"microsoft.com live.com office.com msn.com outlook.com xbox.com github.com",
        @"Twitter" : @"x.com",
        @"Verizon Media" : @"aol.com",
        @"Amazon" : @"amazon.com amazon.co.uk amazon.de amazon.fr",
        @"PayPal" : @"paypalobjects.com",
        @"Adobe" : @"adobe.com",
        @"VK" : @"ok.ru",
        @"Yandex" : @"yandex.com ya.ru"
    }];
    for (NSString *host in all) {
        NSString *who = [all[host] isKindOfClass:[NSDictionary class]] ? all[host][@"d"] : nil;
        if (who) homes[who] = homes[who] ? [homes[who] stringByAppendingFormat:@" %@", host] : host;
    }
    NSMutableArray *r = [NSMutableArray array],
                   *hosts = [[[all.allKeys sortedArrayUsingSelector:@selector(compare:)] mutableCopy] autorelease];
    // A test's own host
    if (getenv("SOW_TRACKERS")) [hosts addObject:@(getenv("SOW_TRACKERS"))];
    for (NSString *host in hosts) {
        NSString *who = [all[host] isKindOfClass:[NSDictionary class]] ? all[host][@"d"] : nil;
        NSMutableArray *at = [NSMutableArray array];
        for (NSString *h in [(who ? homes[who] : host) componentsSeparatedByString:@" "])
            if (![at containsObject:[@"*" stringByAppendingString:h]]) [at addObject:[@"*" stringByAppendingString:h]];
        [r addObject:@{
            @"action" : @{@"type" : @"block"},
            @"trigger" : @{
                @"url-filter" : [NSString stringWithFormat:@"^[^:/]+://([^/]*[.@])?%@[:/]",
                                                           [host stringByReplacingOccurrencesOfString:@"."
                                                                                           withString:@"\\."]],
                @"load-type" : @[ @"third-party" ],
                @"unless-domain" : at
            }
        }];
    }
    d = [NSJSONSerialization dataWithJSONObject:r options:0 error:NULL];
    return [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease];
}

static void made(id l, NSError *e) {
    making = NO;
    if (!l) {
        NSLog(@"Cider: no list of trackers: %@", e);
        return;
    }
    list = [l retain];
    SAID("list ready at %.3f, %d web views\n", CACurrentMediaTime(), (int)controllers.count);
    if (traffic() & Trackers) {
        for (id c in controllers.allObjects)
            [c addContentRuleList:list];
    }
}

static void make(void) {
    if (list || making) return;
    making = YES;
    NSString *text = rules();
    if (!text) {
        made(nil, nil);
        return;
    }
    // A list is compiled once, until it changes
    unsigned long long h = 14695981039346656037ull;
    for (const char *p = text.UTF8String; *p; p++)
        h = (h ^ (unsigned char)*p) * 1099511628211ull;
    identifier = [[Name stringByAppendingFormat:@"%016llx", h] retain];
    NSURL *u = [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/WebKit/Cider"]];
    [[NSFileManager defaultManager] createDirectoryAtURL:u withIntermediateDirectories:YES attributes:nil error:NULL];
    store = [[NSClassFromString(@"WKContentRuleListStore") storeWithURL:u] retain];
    SAID("asked at %.3f\n", CACurrentMediaTime());
    [text retain];
    [store lookUpContentRuleListForIdentifier:identifier
                            completionHandler:^(id l, NSError *e) {
                                if (l) {
                                    made(l, nil);
                                    [text release];
                                    return;
                                }
                                [store getAvailableContentRuleListIdentifiers:^(NSArray *old) {
                                    for (NSString *o in old) {
                                        if ([o hasPrefix:Name] && ![o isEqual:identifier]) {
                                            [store removeContentRuleListForIdentifier:o
                                                                    completionHandler:^(NSError *e){}];
                                        }
                                    }
                                }];
                                [store compileContentRuleListForIdentifier:identifier
                                                    encodedContentRuleList:text
                                                         completionHandler:^(id l, NSError *e) {
                                                             made(l, e);
                                                             [text release];
                                                         }];
                            }];
}

static void apply(void) {
    BOOL on = (traffic() & Trackers) != 0;
    SAID("now %s\n", on ? "on" : "off");
    if (on && !list) {
        make();
        return;
    }
    for (id c in controllers.allObjects)
        on ? [c addContentRuleList:list] : list ? [c removeContentRuleList:list] : (void)0;
}

static id (*old_init)(id, SEL);
static void (*old_none)(id, SEL), (*old_allow)(id, SEL, BOOL), (*old_lists)(id, SEL, BOOL, NSSet *);

static id began(id self, SEL s) {
    if ((self = old_init(self, s))) {
        [controllers addObject:self];
        if (traffic() & Trackers) {
            if (list)
                [self addContentRuleList:list];
            else
                make();
        }
    }
    return self;
}

static void none(id self, SEL s) {
    old_none(self, s);
    if (list && traffic() & Trackers) [self addContentRuleList:list];
}

static void lists(id self, SEL s, BOOL on, NSSet *but) {
    old_lists(self, s, on,
              on && identifier && ![self _allowPrivacyProxy] ? [but ?: [NSSet set] setByAddingObject:identifier] : but);
}

static void allow(id self, SEL s, BOOL on) {
    old_allow(self, s, on);
    SAID("a page may be hidden from: %d\n", on);
    if (!on && identifier && [self _contentBlockersEnabled]) [self _setContentRuleListsEnabled:YES exceptions:nil];
}

// On a Mac the menu has "Reload and Show IP Address" for pages that came through a relay, which none does here.
static void (*old_hidden)(id, SEL, BOOL);

static void hidden(NSMenuItem *self, SEL s, BOOL on) {
    if (on && self.action == sel_registerName("reloadWithInvertedPrivateRelayEnabledSetting:") && traffic() & Trackers)
        on = NO;
    old_hidden(self, s, on);
}

// ---- what Safari asks ----
@interface PrivacyProxyNetworkStatus : NSObject
@end

@implementation PrivacyProxyNetworkStatus

- (unsigned long long)networkStatus {
    return 1;
}

- (unsigned long long)networkType {
    return 0;
}

- (NSString *)networkName {
    return nil;
}

- (id)interface {
    return nil;
}

@end

@interface PrivacyProxyServiceStatus : NSObject
@end

@implementation PrivacyProxyServiceStatus

- (unsigned long long)serviceStatus {
    return 1;
}

- (NSArray *)networkStatuses {
    return @[ [[PrivacyProxyNetworkStatus new] autorelease] ];
}

@end

static void later(dispatch_queue_t q, dispatch_block_t b) { dispatch_async(q ?: dispatch_get_main_queue(), b); }

typedef void (^Number)(unsigned long long, NSError *);
typedef void (^Done)(NSError *);

@interface PrivacyProxyClient : NSObject
@end

@implementation PrivacyProxyClient // the free service, which hides from trackers only

+ (void)getUserTier:(dispatch_queue_t)q completionHandler:(Number)b {
    later(q, ^{ b(1, nil); });
}

+ (void)getPrivacyProxyAccountType:(dispatch_queue_t)q completionHandler:(Number)b {
    later(q, ^{ b(1, nil); });
}

+ (void)getTrafficState:(dispatch_queue_t)q completionandler:(Number)b {
    later(q, ^{ b(traffic(), nil); });
}

+ (void)getServiceStatus:(dispatch_queue_t)q completionHandler:(void (^)(id, NSError *))b {
    later(q, ^{ b([[PrivacyProxyServiceStatus new] autorelease], nil); });
}

+ (void)setTrafficState:(unsigned long long)which
           proxyTraffic:(unsigned long long)t
                  queue:(dispatch_queue_t)q
      completionHandler:(Done)b {
    [[NSUserDefaults standardUserDefaults] setObject:@((traffic() & ~which) | (t & which & Trackers)) forKey:Kept];
    dispatch_async(dispatch_get_main_queue(), ^{ apply(); });
    later(q, ^{
        b(nil);
        notify_post("com.apple.networkserviceproxy.privacy-proxy-configuration-changed");
    });
}

+ (void)setUserTier:(unsigned long long)t queue:(dispatch_queue_t)q completionHandler:(Done)b {
    later(q, ^{ b(nil); });
}

@end

// The settings say how it is done, and what one may notice; and the question before "Reload and Show IP Address" what
// that does here.
static NSString *(*old_text)(id, SEL, NSString *, NSString *, NSString *);

static NSString *text(id self, SEL s, NSString *key, NSString *value, NSString *table) {
    if (key.length > 100 && [key hasPrefix:@"Your IP address can be used to determine"]) {
        return @"Your IP address can be used to determine personal information, like your location. To protect it, "
               @"Cider loads nothing from known trackers. Some adverts, embedded posts and payment buttons will be "
               @"missing. {learn-more-link}";
    }
    if (key.length > 40 && [key hasPrefix:@"Allow “%@” to temporarily see your IP"])
        return @"Allow trackers on “%@” to temporarily see your IP address?";
    if (key.length > 100 && [key hasPrefix:@"Safari is using iCloud Private Relay to hide your IP"]) {
        return @"Cider hides your IP address from known trackers by loading nothing from them. By continuing, trackers "
               @"on “%@” will be able to see it until you reload this tab or go to another website.";
    }
    return old_text(self, s, key, value, table);
}

static void *swap(Class c, const char *name, void *to) {
    Method m = class_getInstanceMethod(c, sel_registerName(name));
    return m ? method_setImplementation(m, (IMP)to) : NULL;
}

__attribute__((constructor)) static void start(void) {
    if (getenv("SOW_SERVICE")) return;
    Class c = objc_getClass("WKUserContentController"), p = objc_getClass("WKWebpagePreferences");
    if (!c || !p || !objc_getClass("AppController")) return;
    controllers = [[NSHashTable weakObjectsHashTable] retain];
    old_init = swap(c, "init", began);
    old_none = swap(c, "removeAllContentRuleLists", none);
    old_allow = swap(p, "_setAllowPrivacyProxy:", allow);
    old_lists = swap(p, "_setContentRuleListsEnabled:exceptions:", lists);
    old_hidden = swap([NSMenuItem class], "setHidden:", hidden);
    old_text = swap([NSBundle class], "localizedStringForKey:value:table:", text);
}
