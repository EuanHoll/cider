// Passkeys (WebAuthn) on web sites. Safari brings Apple's AuthenticationServices, but the daemon that would do the
// work does not run here, so no request ever ended. Apple's classes for the questions stay; what WebKit has put into
// them goes to Windows' own dialog (native/src/passkeys.cpp) instead of the daemon, and the answer comes back in
// Apple's classes. All of it is in Safari itself: WebKit has checked the site there, outside the process that runs
// the page, and it is checked once more here. Nothing about an account is printed.
#import "sow.h"
#import <objc/message.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <elfcalls.h>
#include "../native/src/window.h"

extern const struct elf_calls *_elfcalls;

static int64_t windows(uint32_t op, struct win_call c) {
    static int64_t (*call)(uint32_t, struct win_call *);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *l = &_elfcalls && _elfcalls ? _elfcalls->dlopen("cider-window") : NULL;
        if (l) call = _elfcalls->dlsym(l, "window_call");
    });
    return call ? call(op, &c) : 0;
}

#define W(op, ...) windows(op, (struct win_call){__VA_ARGS__})

static BOOL hello(void) { return W(WIN_PASSKEYS) & 1; }

static int version(void) { return (int)(W(WIN_PASSKEYS) >> 1); }

// A value of one of Apple's objects, or nothing if this Safari has no such thing.
static id get(id o, const char *name) {
    SEL s = sel_registerName(name);
    return [o respondsToSelector:s] ? ((id (*)(id, SEL))objc_msgSend)(o, s) : nil;
}

static NSInteger whole(id o, const char *name) {
    SEL s = sel_registerName(name);
    return [o respondsToSelector:s] ? ((NSInteger (*)(id, SEL))objc_msgSend)(o, s) : 0;
}

static BOOL yes(id o, const char *name) {
    SEL s = sel_registerName(name);
    return [o respondsToSelector:s] && ((BOOL (*)(id, SEL))objc_msgSend)(o, s);
}

// WebKit hands an error of this kind to the page as it is: the numbers are those of its ExceptionCode.
enum { NOT_SUPPORTED = 6, INVALID_STATE = 8, SECURITY = 14, UNKNOWN = 24, CONSTRAINT = 25, NOT_ALLOWED = 31 };

static NSError *failure(int code, NSString *why) {
    return [NSError errorWithDomain:@"WKErrorDomain" code:code userInfo:@{NSLocalizedDescriptionKey : why}];
}

// One sentence for all of them, so that a site does not learn which
static NSError *notAllowed(void) { return failure(NOT_ALLOWED, @"The operation either timed out or was not allowed."); }

@interface NSObject (SOWPasskeys)
- (NSArray *)authorizationRequests;
- (id)presentationContextProvider;
- (id)presentationAnchorForAuthorizationController:(id)c;
- (id)initWithProvider:(id)p credential:(id)c;
- (void *)nativeWindow;
- (id)platformWindow;
- (void)authorizationController:(id)c didCompleteWithAuthorization:(id)a;
- (void)authorizationController:(id)c didCompleteWithError:(NSError *)e;
- (id)configuration;
- (id)websiteDataStore;
- (BOOL)isPersistent;
- (BOOL)isLoading;
- (double)estimatedProgress;
@end

// ---- one question ----
@interface CiderPasskey : NSObject {
@public
    id controller, delegate;
    int64_t number;
    BOOL over, asked, loading;
    double progress;
    struct win_passkey q;
    NSMutableArray *held;
    NSData *client;
    NSView *view;
    NSTimer *watch;
}
@end

@interface CiderPasskey (Leave)
- (void)leave;
@end // the controller is not retained: that is WebKit's
static NSString *const moves[] = {@"loading", @"estimatedProgress"};

@implementation CiderPasskey

// Nobody waits for it any longer
- (void)end {
    over = YES;
    [watch invalidate];
    watch = nil;
    if (!view) return;
    for (int i = 0; i < 2; i++)
        [view removeObserver:self forKeyPath:moves[i]];
    [view autorelease];
    view = nil;
}

// The dialog goes with its page: when that begins to load something else, or its tab is closed or no longer in front.
// This WebKit leaves the dialog there.
- (void)watch:(NSView *)v {
    view = [v retain];
    loading = [(id)v isLoading];
    progress = [(id)v estimatedProgress];
    for (int i = 0; i < 2; i++)
        [v addObserver:self forKeyPath:moves[i] options:0 context:NULL];
    watch = [NSTimer scheduledTimerWithTimeInterval:.3 target:self selector:@selector(look) userInfo:nil repeats:YES];
}

- (void)look {
    if (!view.window || view.isHiddenOrHasHiddenAncestor) [self leave];
}

- (void)observeValueForKeyPath:(NSString *)k ofObject:(id)o change:(NSDictionary *)c context:(void *)x {
    // A frame in the page that loads moves only the progress
    BOOL l = [o isLoading];
    double p = [o estimatedProgress];
    BOOL again = l && (!loading || p < progress);
    loading = l;
    progress = p;
    if (again && !over) dispatch_async(dispatch_get_main_queue(), ^{ [self leave]; });
}

- (void)dealloc {
    [delegate release];
    [held release];
    [client release];
    [super dealloc];
}

@end

// Lies on the controller. When WebKit lets go of that one, because the page or the tab is gone, the dialog goes too.
@interface CiderPasskeyGuard : NSObject {
@public
    CiderPasskey *ask;
}
@end

@implementation CiderPasskeyGuard

- (void)dealloc {
    if (!ask->over) {
        if (ask->asked) W(WIN_PASSKEY_END, .a = ask->number);
        [ask end];
    }
    ask->controller = nil;
    [ask release];
    [super dealloc];
}

@end

static char guardKey;

static void finish(CiderPasskey *a, id answer, NSError *e) {
    // WebKit drops both while it hears this
    if (a->over) return;
    [a end];
    id c = [[a->controller retain] autorelease], d = [[a->delegate retain] autorelease];
    if (answer)
        [d authorizationController:c didCompleteWithAuthorization:answer];
    else
        [d authorizationController:c didCompleteWithError:e];
}

@implementation CiderPasskey (Leave)

- (void)leave {
    if (over) return;
    if (asked) W(WIN_PASSKEY_END, .a = number);
    finish(self, nil, notAllowed());
}

@end

static struct win_bytes bytes(CiderPasskey *a, NSData *d) {
    if (![d isKindOfClass:NSData.class] || !d.length) return (struct win_bytes){0};
    d = [NSData dataWithData:d];
    [a->held addObject:d];
    return (struct win_bytes){d.bytes, d.length};
}

static const uint16_t *words(CiderPasskey *a, NSString *s) {
    NSMutableData *d = [NSMutableData dataWithLength:(s.length + 1) * 2];
    [s getCharacters:d.mutableBytes range:NSMakeRange(0, s.length)];
    [a->held addObject:d];
    return d.bytes;
}

static void salts(CiderPasskey *a, id values, struct win_bytes *to) {
    to[0] = bytes(a, get(values, "saltInput1"));
    to[1] = bytes(a, get(values, "saltInput2"));
}

static int choice(NSString *s, NSString *names, int otherwise) {
    NSUInteger i = s ? [[names componentsSeparatedByString:@" "] indexOfObject:s] : NSNotFound;
    return i == NSNotFound ? otherwise : (int)i + 1;
}

enum { USB = 1, NFC = 2, BLE = 4, INTERNAL = 0x10, HYBRID = 0x20 };

static NSArray *names(int64_t t) {
    NSMutableArray *r = [NSMutableArray array];

    struct {
        int bit;
        NSString *name;
    } all[] = {{USB, @"usb"}, {NFC, @"nfc"}, {BLE, @"ble"}, {INTERNAL, @"internal"}, {HYBRID, @"hybrid"}};

    for (int i = 0; i < 5; i++)
        if (t & all[i].bit) [r addObject:all[i].name];
    return r;
}

// WebKit has made two lists of the site's one, for the Mac itself and for security keys; one that the site gave no
// ways for is in both. A way that Apple has no name for is left out there, then none is told: 0.
static void list(CiderPasskey *a, NSArray *own, int64_t ways, NSArray *keys, NSDictionary *each) {
    NSMutableArray *ids = [NSMutableArray array];
    NSMutableDictionary *how = [NSMutableDictionary dictionary];
    for (id d in own) {
        NSData *i = get(d, "credentialID");
        if (i.length && !how[i]) {
            [ids addObject:i];
            how[i] = @(ways);
        }
    }
    for (id d in keys) {
        NSData *i = get(d, "credentialID");
        int64_t t = 0;
        if (!i.length) continue;
        for (NSString *n in get(d, "transports"))
            t |= [n isEqual:@"usb"] ? USB : [n isEqual:@"nfc"] ? NFC : [n isEqual:@"ble"] ? BLE : 0;
        if (!how[i])
            [ids addObject:i];
        else
            t = t ? t | [how[i] longLongValue] : 0;
        how[i] = @(t);
    }
    if (!ids.count) return;
    NSMutableData *d = [NSMutableData dataWithLength:ids.count * sizeof(struct win_passkey_id)];
    struct win_passkey_id *p = d.mutableBytes;
    [a->held addObject:d];
    for (NSData *i in ids) {
        p->id = bytes(a, i);
        p->transports = [how[i] longLongValue];
        if (each[i]) salts(a, each[i], p->salt);
        p++;
    }
    a->q.ids = d.bytes;
    a->q.id_count = ids.count;
}

// The site must be a real name of its own, not everybody's (co.uk), and the page one that may ask at all. Whether the
// two belong together WebKit has settled before, in Safari itself and not in the process that runs the page: the
// page's host is the site or lies under it, or the site names the page's origin in its /.well-known/webauthn
// ("related origins", as shops with a domain for each country have).
static BOOL belongs(NSString *site, NSString *origin) {
    NSURLComponents *u = [NSURLComponents componentsWithString:origin];
    NSString *host = u.host.lowercaseString, *scheme = u.scheme.lowercaseString;
    site = site.lowercaseString;
    if (!host.length || !site.length) return NO;
    BOOL local = [host isEqual:@"localhost"] || [host hasSuffix:@".localhost"];
    if (![scheme isEqual:@"https"] && !(local && [scheme isEqual:@"http"])) return NO;
    // An address is no name
    if ([host rangeOfString:@":"].length ||
        ![host rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789."].invertedSet]
             .length)
        return NO;
    if ([host isEqual:site]) return YES;
    BOOL under = [host hasSuffix:[@"." stringByAppendingString:site]];
    if (under && [site isEqual:@"localhost"]) return YES;
    if (!under && ![scheme isEqual:@"https"]) return NO; // a related one only for a page that came safely
    static const char *(*topLevel)(const char *, size_t);
    if (!topLevel) topLevel = dlsym(RTLD_DEFAULT, "_CFHostGetTopLevelDomain");
    const char *s = site.UTF8String, *top = topLevel ? topLevel(s, strlen(s)) : NULL;
    return top && top != s && [site rangeOfString:@"."].length;
}

// What the passkey signs the hash of. Windows wants to see it, so it is made here, in the order that the standard
// asks for.
static NSData *clientData(id d, BOOL create) {
    NSString *origin = get(d, "origin"), *top = get(d, "topOrigin"),
             *challenge = [get(d, "challenge") base64EncodedStringWithOptions:0];
    BOOL cross = whole(d, "crossOrigin") == 1;
    challenge = [[[challenge stringByReplacingOccurrencesOfString:@"+" withString:@"-"]
        stringByReplacingOccurrencesOfString:@"/"
                                  withString:@"_"] stringByReplacingOccurrencesOfString:@"=" withString:@""];
    NSMutableCharacterSet *odd = [NSMutableCharacterSet characterSetWithRange:NSMakeRange(0x21, 0x7e)];
    [odd removeCharactersInString:@"\"\\"];
    [odd invert];
    if (!challenge.length || !origin.length || [origin rangeOfCharacterFromSet:odd].length ||
        (cross && [top rangeOfCharacterFromSet:odd].length))
        return nil;
    NSString *json = [NSString
        stringWithFormat:@"{\"type\":\"webauthn.%s\",\"challenge\":\"%@\",\"origin\":\"%@\",\"crossOrigin\":%s",
                         create ? "create" : "get", challenge, origin, cross ? "true" : "false"];
    if (cross && top.length) json = [json stringByAppendingFormat:@",\"topOrigin\":\"%@\"", top];
    return [[json stringByAppendingString:@"}"] dataUsingEncoding:NSUTF8StringEncoding];
}

static NSView *page(NSView *v) {
    if ([v isKindOfClass:objc_getClass("WKWebView")]) return v;
    for (NSView *s in v.subviews) {
        NSView *p = page(s);
        if (p) return p;
    }
    return nil;
}

static NSView *pageOf(id delegate) {
    NSView *v = nil;
    return object_getInstanceVariable(delegate, "m_view", (void **)&v) && [v isKindOfClass:objc_getClass("WKWebView")]
               ? v
               : nil;
}

static uint64_t handle(NSWindow *w) {
    id p = [w platformWindow], n = nil;
    if (!p || !object_getInstanceVariable(p, "_window", (void **)&n) || ![n respondsToSelector:@selector(nativeWindow)])
        return 0;
    return (uint64_t)[n nativeWindow];
}

// ---- the answer ----
// Apple's classes for it can only be filled by the daemon. These are theirs with other getters, which read a
// dictionary.
static char valuesKey;

static id value(id self, SEL s) {
    return [objc_getAssociatedObject(self, &valuesKey) objectForKey:NSStringFromSelector(s)];
}

static NSInteger numberValue(id self, SEL s) { return [value(self, s) integerValue]; }

static BOOL flagValue(id self, SEL s) { return [value(self, s) boolValue]; }

static id same(id self, SEL s, NSZone *z) { return [self retain]; }

static id filled(const char *name, NSDictionary *values) {
    char own[128];
    snprintf(own, sizeof own, "Cider%s", name);
    Class c = objc_getClass(own);
    if (!c) {
        Class up = objc_getClass(name);
        if (!up || !(c = objc_allocateClassPair(up, own, 0))) return nil;
        for (NSString *n in @[
                 @"credentialID", @"rawAttestationObject", @"rawClientDataJSON", @"rawAuthenticatorData", @"signature",
                 @"userID", @"transports", @"prf", @"largeBlob", @"first", @"second", @"readData"
             ])
            class_addMethod(c, NSSelectorFromString(n), (IMP)value, "@@:");
        class_addMethod(c, sel_registerName("attachment"), (IMP)numberValue, "q@:");
        class_addMethod(c, sel_registerName("copyWithZone:"), (IMP)same, "@@:^v");
        for (NSString *n in @[ @"isSupported", @"didWrite" ])
            class_addMethod(c, NSSelectorFromString(n), (IMP)flagValue, "c@:");
        if (strstr(name, "SecurityKeyPublicKeyCredentialAssertion"))
            class_addMethod(c, sel_registerName("appID"), (IMP)flagValue, "c@:");
        objc_registerClassPair(c);
    }
    id o = [[c alloc] autorelease];
    objc_setAssociatedObject(o, &valuesKey, values, OBJC_ASSOCIATION_RETAIN);
    return o;
}

static NSData *data(struct win_bytes b) { return b.size > 0 ? [NSData dataWithBytes:b.data length:b.size] : nil; }

static id answer(CiderPasskey *a) {
    struct win_passkey *q = &a->q;
    BOOL create = q->flags & PASSKEY_CREATE;
    int64_t used = q->answer.used;
    BOOL own = used ? used & INTERNAL : q->attachment != 2, key = NO;
    NSMutableDictionary *v = [NSMutableDictionary dictionary], *prf = [NSMutableDictionary dictionary];
    v[@"credentialID"] = data(q->answer.id);
    v[@"rawClientDataJSON"] = a->client;
    v[@"attachment"] = own ? @0 : @1;
    if (!q->answer.id.size || !q->answer.data.size) return nil;
    NSData *first = data(q->answer.secret[0]), *second = data(q->answer.secret[1]);
    if (first) prf[@"first"] = first;
    if (second) prf[@"second"] = second;
    prf[@"isSupported"] = @((q->answer.flags & PASSKEY_HAS_PRF) || first);
    if (q->flags & PASSKEY_PRF && (create || first)) v[@"prf"] = filled("NSObject", prf);
    if (create) {
        // WebKit always says "internal, hybrid" of the first class, so only what this computer or a phone keeps goes
        // into it.
        v[@"rawAttestationObject"] = data(q->answer.data);
        v[@"transports"] = names(q->answer.transports);
        key = !own && !(q->blob && used == HYBRID);
        if (q->blob)
            v[@"largeBlob"] = filled("NSObject", @{@"isSupported" : @((q->answer.flags & PASSKEY_HAS_BLOB) != 0)});
    } else {
        v[@"rawAuthenticatorData"] = data(q->answer.data);
        v[@"signature"] = data(q->answer.signature) ?: [NSData data];
        v[@"userID"] = data(q->answer.user) ?: [NSData data];
        key = q->appid != NULL;
        v[@"appID"] = @((q->answer.flags & PASSKEY_OLD_NAME) != 0);
        BOOL done = q->answer.flags & PASSKEY_HAS_BLOB;
        if (q->blob) {
            NSMutableDictionary *b = [NSMutableDictionary dictionaryWithObject:@(done && q->blob == 2)
                                                                        forKey:@"didWrite"];
            if (done && q->blob == 1) b[@"readData"] = data(q->answer.blob) ?: [NSData data];
            v[@"largeBlob"] = filled("NSObject", b);
        }
    }
    char name[100];
    snprintf(name, sizeof name, "ASAuthorization%sPublicKeyCredential%s", key ? "SecurityKey" : "Platform",
             create ? "Registration" : "Assertion");
    id c = filled(name, v), provider = [[[objc_getClass("ASAuthorizationPlatformPublicKeyCredentialProvider") alloc]
                                initWithRelyingPartyIdentifier:[NSString stringWithCharacters:q->site
                                                                                       length:({
                                                                                           int n = 0;
                                                                                           while (q->site[n])
                                                                                               n++;
                                                                                           n;
                                                                                       })]] autorelease];
    return c ? [[[objc_getClass("ASAuthorization") alloc] initWithProvider:provider credential:c] autorelease] : nil;
}

// ---- the question ----

// own: for the Mac itself, key: for a security key; the site asked once, so both become one question
static NSError *question(CiderPasskey *a, id own, id key, BOOL create) {
    struct win_passkey *q = &a->q;
    id any = create ? key ?: own : own ?: key, client = get(any, "clientData");
    NSString *site = get(any, "relyingPartyIdentifier");
    a->held = [NSMutableArray new];
    if (!belongs(site, get(client, "origin")) || (own && key && ![site isEqual:get(own, "relyingPartyIdentifier")]))
        return failure(SECURITY, @"The origin of the document is not authorized for the provided RP ID.");
    if (!(a->client = [clientData(client, create) retain])) return notAllowed();
    // WebKit does not pass on the site's time
    q->site = words(a, site);
    q->client = bytes(a, a->client);
    q->timeout = 5 * 60 * 1000;
    q->verification = choice(get(any, "userVerificationPreference"), @"required preferred discouraged", 2);
    id prf = get(own, "prf") ?: get(key, "prf"), blob = get(own, "largeBlob");
    if (prf) {
        q->flags |= PASSKEY_PRF;
        salts(a, get(prf, "inputValues"), q->salt);
    }
    NSArray *ownIds = get(own, create ? "excludedCredentials" : "allowedCredentials"),
            *keyIds = get(key, create ? "excludedCredentials" : "allowedCredentials");
    if (create) {
        NSString *name = get(any, "name") ?: @"", *display = get(any, "displayName");
        q->flags |= PASSKEY_CREATE;
        q->attachment = own && key ? 0 : own ? 1 : 2;
        q->name = words(a, name);
        q->display = words(a, display.length ? display : name);
        q->user = bytes(a, get(any, "userID"));
        NSMutableData *kinds = [NSMutableData data];
        for (id p in get(any, "credentialParameters")) {
            int32_t k = (int32_t)whole(p, "algorithm");
            [kinds appendBytes:&k length:4];
        }
        if (!kinds.length) [kinds appendBytes:(int32_t[]){-7, -257} length:8];
        [a->held addObject:kinds];
        q->algorithms = kinds.bytes;
        q->algorithm_count = kinds.length / 4;
        NSString *proof = get(key, "attestationPreference") ?: get(own, "attestationPreference");
        q->attestation = choice(proof, @"none indirect direct", 1);
        if ([proof isEqual:@"enterprise"]) {
            q->attestation = 3;
            q->flags |= PASSKEY_ENTERPRISE;
        }
        int resident = key ? choice(get(key, "residentKeyPreference"), @"required preferred discouraged", 3) : 1;
        q->flags |= resident == 1 ? PASSKEY_RESIDENT : resident == 2 ? PASSKEY_PREFER_RESIDENT : 0;
        // Windows has these only with a passkey that is found without its id
        if (blob) {
            BOOL must = !whole(blob, "supportRequirement");
            q->blob = must ? 1 : resident == 3 || version() < 5 ? 0 : 2;
            if (q->blob) q->flags = (q->flags & ~PASSKEY_PREFER_RESIDENT) | PASSKEY_RESIDENT;
        }
        list(a, ownIds, INTERNAL | HYBRID, keyIds, nil);
    } else {
        NSString *old = get(key, "appID");
        if (old.length) q->appid = words(a, old);
        if (blob) {
            q->blob = whole(blob, "operation") ? 2 : 1;
            q->blob_data = bytes(a, get(blob, "dataToWrite"));
        }
        list(a, ownIds, yes(own, "shouldShowHybridTransport") ? INTERNAL | HYBRID : INTERNAL, keyIds,
             get(prf, "perCredentialInputValues"));
    }
    NSMutableData *room = [NSMutableData dataWithLength:1 << 18];
    [a->held addObject:room];
    q->out = room.mutableBytes;
    q->room = room.length;
    return nil;
}

static void (*old_perform)(id, SEL), (*old_assisted)(id, SEL), (*old_cancel)(id, SEL);

// NO: not about passkeys. byItself: the page asked for a hint in a text field, not for a dialog
static BOOL ask(id self, BOOL byItself) {
    id own = nil, key = nil;
    BOOL create = NO;
    for (id r in [self authorizationRequests]) {
        const char *n = class_getName([r class]);
        if (!strstr(n, "PublicKeyCredential")) return NO;
        if (strstr(n, "Platform"))
            own = r;
        else
            key = r;
        create = strstr(n, "Registration") != NULL;
    }
    if (!own && !key) return NO;
    static int64_t last;
    CiderPasskey *a = [[CiderPasskey new] autorelease];
    a->number = ++last;
    a->controller = self;
    a->delegate = [get(self, "delegate") retain];
    CiderPasskeyGuard *g = [[CiderPasskeyGuard new] autorelease];
    g->ask = [a retain];
    objc_setAssociatedObject(self, &guardKey, g, OBJC_ASSOCIATION_RETAIN);
    NSError *e = byItself ? failure(NOT_SUPPORTED, @"Conditional mediation is not supported.")
                 : create && whole(own, "requestStyle") ? notAllowed()
                                                        : question(a, own, key, create);
    NSWindow *w = nil;
    uint64_t h = 0;
    // A page in a tab behind has no window, and no business with a dialog
    if (!e) {
        w = [[self presentationContextProvider] presentationAnchorForAuthorizationController:self];
        h = w.visible ? handle(w) : 0;
        if (!h) e = notAllowed();
    }
    if (e) {
        dispatch_async(dispatch_get_main_queue(), ^{ finish(a, nil, e); });
        return YES;
    }
    NSView *v = pageOf(a->delegate) ?: page(w.contentView);
    if (v && ![[[v configuration] websiteDataStore] isPersistent]) a->q.flags |= PASSKEY_PRIVATE;
    if (v) [a watch:v];
    // Waits for the user, who may take minutes; the windows go on meanwhile
    a->asked = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int64_t r = W(WIN_PASSKEY, .window = h, .a = a->number, .p = &a->q);
        dispatch_async(dispatch_get_main_queue(), ^{
            id c = r == PASSKEY_DONE && !a->over ? answer(a) : nil;
            finish(a, c,
                   c ? nil
                   : r == PASSKEY_EXISTS
                       ? failure(INVALID_STATE,
                                 @"One of the excluded credentials is already registered with this authenticator.")
                   : r == PASSKEY_CONSTRAINT ? failure(CONSTRAINT, @"No authenticator can do what the site asks for.")
                   : r == PASSKEY_UNSUPPORTED
                       ? failure(NOT_SUPPORTED, @"This computer cannot do what the site asks for.")
                   : r == PASSKEY_DONE || r == PASSKEY_FAILED ? failure(UNKNOWN, @"The passkey could not be used.")
                                                              : notAllowed());
        });
    });
    return YES;
}

static void perform(id self, SEL s) {
    if (!ask(self, NO)) old_perform(self, s);
}

static void assisted(id self, SEL s) {
    if (!ask(self, YES)) old_assisted(self, s);
}

// WebKit goes on only when it has heard of the end
static void cancel(id self, SEL s) {
    CiderPasskeyGuard *g = objc_getAssociatedObject(self, &guardKey);
    if (!g) {
        old_cancel(self, s);
        return;
    }
    CiderPasskey *a = g->ask;
    if (a->over) return;
    if (a->asked) W(WIN_PASSKEY_END, .a = a->number);
    // Windows may be slow to take its dialog away; the page need not wait for that
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, a->asked ? 2 * NSEC_PER_SEC : 0), dispatch_get_main_queue(),
                   ^{ finish(a, nil, notAllowed()); });
}

// ---- what a site may know before ----
static void can(id self, SEL s, NSString *site, void (^done)(BOOL)) { done(version() > 0); }

static void forbidden(id self, SEL s, NSString *site, void (^done)(BOOL)) { done(NO); }

static BOOL configured(id self, SEL s) { return hello(); }

// WebKit asks this for two things: whether this computer can know its user (then the next question is `configured`),
// and whether passkeys can be offered in a text field. They cannot, so the second hears no.
static BOOL alternate(id self, SEL s) {
    Dl_info i;
    return version() > 0 && !(dladdr(__builtin_return_address(0), &i) && i.dli_sname &&
                              strstr(i.dli_sname, "isConditionalMediationAvailable"));
}

static void capabilities(id self, SEL s, NSString *site, void (^done)(NSDictionary *)) {
    int v = version();
    BOOL h = hello();
    done(@{
        @"conditionalCreate" : @NO,
        @"conditionalGet" : @NO,
        @"conditionalMediation" : @NO,
        @"hybridTransport" : @(v >= 6),
        @"passkeyPlatformAuthenticator" : @(h || v >= 6),
        @"userVerifyingPlatformAuthenticator" : @(h),
        @"extension:largeBlob" : @(v >= 5),
        @"extension:prf" : @(v >= 6),
        @"signalAllAcceptedCredentials" : @NO,
        @"signalCurrentUserDetails" : @NO,
        @"signalUnknownCredential" : @NO
    });
}

// A newer WebKit passes on the site's choice of algorithms here too, where a request takes it; this one tells none to
// a request for the Mac itself
static char kindsKey;

static id kinds(id self, SEL s) { return objc_getAssociatedObject(self, &kindsKey); }

static void setKinds(id self, SEL s, NSArray *k) {
    objc_setAssociatedObject(self, &kindsKey, [[k copy] autorelease], OBJC_ASSOCIATION_RETAIN);
}

static BOOL install(void) {
    Class c = objc_getClass("ASAuthorizationController"), i = objc_getClass("ASCWebKitSPISupport"),
          m = objc_getClass("ASAuthorizationWebBrowserPublicKeyCredentialManager"),
          r = objc_getClass("ASAuthorizationPlatformPublicKeyCredentialRegistrationRequest");
    if (!c || !i) return NO;
#define HOOK(name, to) old_##to = (void *)class_replaceMethod(c, sel_registerName(name), (IMP)to, "v@:")
    HOOK("performRequests", perform);
    HOOK("performAutoFillAssistedRequests", assisted);
    HOOK("cancel", cancel);
    i = object_getClass(i);
    class_replaceMethod(i, sel_registerName("getCanCurrentProcessAccessPasskeysForRelyingParty:withCompletionHandler:"),
                        (IMP)can, "v@:@@?");
    class_replaceMethod(i, sel_registerName("getArePasskeysDisallowedForRelyingParty:withCompletionHandler:"),
                        (IMP)forbidden, "v@:@@?");
    class_replaceMethod(i, sel_registerName("getClientCapabilitiesForRelyingParty:withCompletionHandler:"),
                        (IMP)capabilities, "v@:@@?");
    class_replaceMethod(i, sel_registerName("shouldUseAlternateCredentialStore"), (IMP)alternate, "c@:");
    if (m) {
        class_replaceMethod(object_getClass(m), sel_registerName("isDeviceConfiguredForPasskeys"), (IMP)configured,
                            "c@:");
    }
    if (r) {
        class_addMethod(r, sel_registerName("credentialParameters"), (IMP)kinds, "@@:");
        class_addMethod(r, sel_registerName("setCredentialParameters:"), (IMP)setKinds, "v@:@");
    }
    return YES;
}

__attribute__((constructor)) static void SOWInstallPasskeys(void) {
    // The programs that run pages have no part in this
    char path[1024];
    uint32_t n = sizeof path;
    if (_NSGetExecutablePath(path, &n) || !strstr(path, ".app/Contents/MacOS/Safari")) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!install()) fprintf(stderr, "[passkeys] no AuthenticationServices\n");
    });
}
