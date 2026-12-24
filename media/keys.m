// AVContentKeySession for PlayReady. WebKit's own EME code asks these classes for a licence request and hands them
// the licence. On a Mac that is FairPlay, which does not exist here. The page script in compat/protectedfilms.m hands
// over a PlayReady request in the shape that WebKit expects: {"sinf": [key IDs as WebKit reads them], "cider":
// {"level": 2000 or 3000, "type": "cenc" or "keyids", "data": base64}}. Anything else fails, as it did before.
#import "protected.h"
#import <AVFoundation/AVFoundation.h>

NAMED(AVContentKeySystemFairPlayStreaming);
NAMED(AVContentKeyRequestRandomDeviceIdentifierSeedKey);
NAMED(AVContentKeyRequestShouldRandomizeDeviceIdentifierKey);

// AVContentKeyRequestStatus
enum { ASKING, RECEIVED, RENEWED, RETRIED, CANCELLED, REFUSED };

#define OUTPUT_ERROR -42811 // WebKit makes the key status "output-restricted" of it

@class SOWKeyRequest;

@protocol SOWKeyListener
- (void)contentKeySession:(id)s didProvideContentKeyRequest:(id)r;
- (void)contentKeySession:(id)s didProvideRenewingContentKeyRequest:(id)r;
- (void)contentKeySession:(id)s contentKeyRequestDidSucceed:(id)r;
- (void)contentKeySession:(id)s contentKeyRequest:(id)r didFailWithError:(NSError *)e;
- (void)contentKeySession:(id)s externalProtectionStatusDidChangeForContentKeyRequest:(id)r;
@end

// listener: weak
@interface SOWKeySession : AVContentKeySession {
@public
    uint32_t number;
    id listener;
    dispatch_queue_t queue;
    NSData *name;
    NSHashTable *recipients;
}
@end

@interface AVContentKey : NSObject {
@public
    long protection;
    uint32_t number;
    id specifier;
}
@end

@interface SOWKeyResponse : AVContentKeyResponse {
@public
    NSData *data;
}
@end

@interface SOWKeyRequest : AVContentKeyRequest {
@public
    uint32_t number;
    SOWKeySession *session;
    id identifier;
    NSData *initializationData, *waiting;
    NSDictionary *options;
    long status;
    NSError *error;
    AVContentKey *key;
    void (^answer)(NSData *, NSError *);
    BOOL asked, taken, renewing, told;
}
@end

static NSError *problem(long code, NSString *why) {
    return [NSError errorWithDomain:AVFoundationErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey : why}];
}

// The key IDs as WebKit's parser wants them: what is in a 'sinf' box, with 'schm' and 'schi'
static NSString *kidBox(const uint8_t *kid) {
    uint8_t b[] = {0, 0, 0, 20, 's', 'c', 'h', 'm', 0, 0, 0, 0,  'c', 'e', 'n', 'c', 0, 1, 0, 0,
                   0, 0, 0, 40, 's', 'c', 'h', 'i', 0, 0, 0, 32, 't', 'e', 'n', 'c', 0, 0, 0, 0,
                   0, 0, 1, 8,  0,   0,   0,   0,   0, 0, 0, 0,  0,   0,   0,   0,   0, 0, 0, 0};
    memcpy(b + sizeof b - 16, kid, 16);
    return [[NSData dataWithBytes:b length:sizeof b] base64EncodedStringWithOptions:0];
}

// WebKit has one status for all of a request's keys, but a licence often has some that this screen may not show (4K
// wants another cable than HD does), and a page has to know which, or it fetches those pieces. So the keys that
// cannot be used go along as two key IDs that are none: mark, number, status, half of the real one. playready.js
// reads them. A third kind counts how often a film had to wait for one of the keys: WebKit has no way to tell the
// page of that (waitingforkey) once it has the keys.
static void tellOther(NSMutableArray *to, const uint8_t *kid, int number, int status) {
    for (int half = 0; half < 2; half++) {
        uint8_t b[16] = {'c', 'i', 'd', 'e', 'r', half, number, status};
        memcpy(b + 8, kid + half * 8, 8);
        [to addObject:kidBox(b)];
    }
}

static NSString *waitBox(int count) {
    uint8_t b[16] = {'c', 'i', 'd', 'e', 'r', 2, 0, count};
    return kidBox(b);
}

@implementation AVContentKey

- (void)dealloc {
    [specifier release];
    [super dealloc];
}

- (id)contentKeySpecifier {
    return specifier;
}

// 0: pending, 1: sufficient, 2: insufficient
- (long)externalContentProtectionStatus {
    return protection;
}

- (void)revoke {
    struct film_message m = {FILM_KEYS_END, number};
    SOWFilmSend(m, NULL, 0);
}

@end

@implementation SOWKeyResponse

- (void)dealloc {
    [data release];
    [super dealloc];
}

@end

@implementation SOWKeyRequest

- (void)dealloc {
    if (asked) {
        SOWFilmHear(number, nil);
        struct film_message m = {FILM_KEYS_END, number};
        SOWFilmSend(m, NULL, 0);
    }
    [session release];
    [identifier release];
    [initializationData release];
    [waiting release];
    [options release];
    [error release];
    [key release];
    [answer release];
    [super dealloc];
}

- (id)identifier {
    return identifier;
}

- (NSData *)initializationData {
    return initializationData;
}

- (NSDictionary *)options {
    return options;
}

- (long)status {
    return status;
}

- (NSError *)error {
    return error;
}

- (AVContentKey *)contentKey {
    return status == RECEIVED || status == RENEWED ? key : nil;
}

- (id)contentKeySpecifier {
    return nil;
}

- (BOOL)canProvidePersistableContentKey {
    return NO;
}

- (BOOL)renewsExpiringResponseData {
    return renewing;
}

- (long)externalContentProtectionStatus {
    return key->protection;
}

- (BOOL)willOutputBeObscuredDueToInsufficientExternalProtectionForDisplays:(NSArray *)d {
    return key->protection == 2;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<PlayReady request %u, status %ld>", number, status];
}

- (void)on:(void (^)(id<SOWKeyListener> l, SOWKeySession *s))f {
    SOWKeySession *s = session;
    id l = objc_loadWeakRetained(&s->listener);
    dispatch_async(s->queue ?: dispatch_get_main_queue(), ^{
        if (l) f(l, s);
        [l release];
    });
}

- (void)makeStreamingContentKeyRequestDataForApp:(NSData *)app
                               contentIdentifier:(NSData *)content
                                         options:(NSDictionary *)o
                               completionHandler:(void (^)(NSData *, NSError *))done {
    if (waiting) {
        NSData *d = [waiting autorelease];
        waiting = nil;
        done(d, nil);
        return;
    }
    NSDictionary *all = initializationData
                            ? [NSJSONSerialization JSONObjectWithData:initializationData options:0 error:NULL]
                            : nil,
                 *x = [all isKindOfClass:[NSDictionary class]] ? all[@"cider"] : nil;
    NSString *t = [x isKindOfClass:[NSDictionary class]] ? x[@"data"] : nil;
    NSData *d = [t isKindOfClass:[NSString class]]
                    ? [[[NSData alloc] initWithBase64EncodedString:t options:0] autorelease]
                    : nil;
    if (!d.length || asked) {
        done(nil, problem(-11835, @"there is no FairPlay here"));
        return;
    }
    // WebKit's own number for this site and this profile: PlayReady keeps its data apart by it
    NSData *seed = o[@"AVContentKeyRequestRandomDeviceIdentifierSeedKey"];
    const uint8_t *b = seed.bytes;
    NSMutableData *m = [NSMutableData dataWithCapacity:40 + d.length];
    for (NSUInteger i = 0; i < 20; i++) {
        char h[3];
        snprintf(h, 3, "%02x", i < seed.length ? b[i] : 0);
        [m appendBytes:h length:2];
    }
    [m appendData:d];
    asked = YES;
    answer = [done copy];
    id *weak = calloc(1, sizeof *weak);
    objc_initWeak(weak, self);
    SOWFilmHear(number, ^(const struct film_message *f, NSData *data, uint64_t when) {
        SOWKeyRequest *r = objc_loadWeakRetained(weak);
        [r hear:f data:data];
        [r release];
    });
    struct film_message f = {FILM_KEYS, number, session->number};
    f.number = [x[@"level"] intValue] >= 3000 ? 3000 : 2000;
    f.time = [x[@"type"] isEqual:@"keyids"];
    LOG("keys %u: PlayReady %g, %lu bytes", number, f.number, (unsigned long)d.length);
    if (!SOWFilmSend(f, m.bytes, m.length))
        [self answer:nil error:problem(-11835, @"this Windows has no PlayReady for us")];
}

- (void)answer:(NSData *)d error:(NSError *)e {
    void (^a)(NSData *, NSError *) = [answer autorelease];
    answer = nil;
    if (a) a(d, e);
}

- (void)hear:(const struct film_message *)m data:(NSData *)d {
    if (m->kind == FILM_REQUEST) {
        LOG("keys %u: message of %lu bytes, kind %u", number, (unsigned long)d.length, m->track);
        if (answer) {
            [self answer:d error:nil];
            return;
        }
        [waiting release];
        waiting = [d retain];
        renewing = YES;
        [self
            on:^(id<SOWKeyListener> l, SOWKeySession *s) { [l contentKeySession:s didProvideContentKeyRequest:self]; }];
    } else if (m->kind == FILM_TAKEN) {
        int32_t e = (int32_t)(int64_t)m->number;
        LOG("keys %u: licence %s 0x%08x", number, e < 0 ? "refused" : "taken", (unsigned)e);
        if (e < 0) {
            [self fail:problem(e, @"Windows' PlayReady does not take this licence")];
            return;
        }
        taken = YES;
        told = NO;
        if (key->protection) {
            [self done];
        } else {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(),
                           ^{ [self done]; });
        }
    } else if (m->kind == FILM_STATUS) {
        const uint8_t *p = d.bytes;
        NSMutableArray *good = [NSMutableArray array], *held = [NSMutableArray array], *others = [NSMutableArray array];
        int dead = 0;
        for (NSUInteger i = 0; i + 17 <= d.length; i += 17) {
            int s = p[i + 16];
            if (s == FILM_USABLE || s == FILM_DOWNSCALED)
                [good addObject:kidBox(p + i)];
            else if (s == FILM_NOT_ALLOWED || s == FILM_RESTRICTED)
                [held addObject:kidBox(p + i)];
            else
                dead++;
            if (s != FILM_USABLE) tellOther(others, p + i, (int)(i / 17) & 255, s);
        }
        if (m->track) [others addObject:waitBox(m->track & 255)];
        LOG("keys %u: %lu usable, %lu held back, %d other", number, (unsigned long)good.count,
            (unsigned long)held.count, dead);
        if (!good.count && !held.count) {
            if (taken && dead) {
                status = REFUSED;
                key->protection = 0;
                [self changed];
            }
            return;
        }
        // WebKit reads the key IDs out of this again each time, and has one status for all of a request's keys: those
        // that can be used, if there are any, and beside them what the others are
        NSMutableDictionary *x = [[[NSJSONSerialization JSONObjectWithData:initializationData options:0
                                                                     error:NULL] mutableCopy] autorelease];
        x[@"sinf"] = [good.count ? good : held arrayByAddingObjectsFromArray:others];
        NSData *n = [NSJSONSerialization dataWithJSONObject:x options:0 error:NULL];
        [initializationData autorelease];
        initializationData = [n retain];
        key->protection = good.count ? 1 : 2;
        if (taken && !told)
            [self done];
        else if (told)
            [self changed];
    } else if (m->kind == FILM_FAILED) {
        LOG("keys %u failed: 0x%08x at %.*s", number, (unsigned)(int32_t)(int64_t)m->number, (int)d.length,
            (char *)d.bytes);
        if (answer)
            [self answer:nil error:problem((int32_t)(int64_t)m->number, @"PlayReady cannot start")];
        else
            [self fail:problem((int32_t)(int64_t)m->number, @"PlayReady stopped")];
    }
}

- (void)done {
    if (told) return;
    told = YES;
    status = renewing ? RENEWED : RECEIVED;
    if (!key->protection) key->protection = 1;
    [self on:^(id<SOWKeyListener> l, SOWKeySession *s) { [l contentKeySession:s contentKeyRequestDidSucceed:self]; }];
}

- (void)changed {
    [self on:^(id<SOWKeyListener> l, SOWKeySession *s) {
        [l contentKeySession:s externalProtectionStatusDidChangeForContentKeyRequest:self];
    }];
}

- (void)fail:(NSError *)e {
    status = REFUSED;
    [error autorelease];
    error = [e retain];
    [self on:^(id<SOWKeyListener> l, SOWKeySession *s) {
        [l contentKeySession:s contentKeyRequest:self didFailWithError:e];
    }];
}

- (void)processContentKeyResponse:(id)r {
    NSData *d = [r isKindOfClass:[SOWKeyResponse class]] ? ((SOWKeyResponse *)r)->data : nil;
    struct film_message m = {FILM_LICENCE, number};
    if (!asked || !d.length || !SOWFilmSend(m, d.bytes, d.length)) [self fail:problem(-11835, @"no licence")];
}

- (void)processContentKeyResponseError:(NSError *)e {
    [self fail:e];
}

@end

@interface SOWKeyGroup : NSObject {
@public
    SOWKeySession *session;
    NSData *name;
}
@end

@implementation SOWKeyGroup

- (void)dealloc {
    [session release];
    [name release];
    [super dealloc];
}

- (NSData *)contentProtectionSessionIdentifier {
    return name;
}

- (void)processContentKeyRequestWithIdentifier:(id)i initializationData:(NSData *)d options:(NSDictionary *)o {
    [session processContentKeyRequestWithIdentifier:i initializationData:d options:o];
}

- (BOOL)associateContentKeyRequest:(id)r {
    return YES;
}

- (void)expire {
}

@end

static NSData *random16(void) {
    uint8_t b[16];
    arc4random_buf(b, 16);
    return [NSData dataWithBytes:b length:16];
}

@implementation SOWKeySession

- (id)init {
    if ((self = [super init])) {
        number = SOWFilmNumber();
        name = [random16() retain];
        recipients = [[NSHashTable weakObjectsHashTable] retain];
    }
    return self;
}

- (void)dealloc {
    objc_storeWeak(&listener, nil);
    if (queue) dispatch_release(queue);
    [name release];
    [recipients release];
    [super dealloc];
}

- (void)setDelegate:(id)d queue:(dispatch_queue_t)q {
    objc_storeWeak(&listener, d);
    if (q) dispatch_retain(q);
    if (queue) dispatch_release(queue);
    queue = q;
}

- (id)delegate {
    return [objc_loadWeakRetained(&listener) autorelease];
}

- (dispatch_queue_t)delegateQueue {
    return queue;
}

- (NSString *)keySystem {
    return sow_AVContentKeySystemFairPlayStreaming;
}

- (NSURL *)storageURL {
    return nil;
}

- (NSData *)contentProtectionSessionIdentifier {
    return name;
}

- (void)expire {
}

- (void)addContentKeyRecipient:(id)r {
    if (r) [recipients addObject:r];
}

- (void)removeContentKeyRecipient:(id)r {
    if (r) [recipients removeObject:r];
}

- (NSArray *)contentKeyRecipients {
    return recipients.allObjects;
}

- (id)makeContentKeyGroup {
    SOWKeyGroup *g = [[SOWKeyGroup new] autorelease];
    g->session = [self retain];
    g->name = [random16() retain];
    return g;
}

- (void)processContentKeyRequestWithIdentifier:(id)i initializationData:(NSData *)d options:(NSDictionary *)o {
    SOWKeyRequest *r = [[SOWKeyRequest new] autorelease];
    r->number = SOWFilmNumber();
    r->session = [self retain];
    r->identifier = [i retain];
    r->initializationData = [d copy];
    r->options = [o copy] ?: [NSDictionary new];
    r->key = [AVContentKey new];
    r->key->number = r->number;
    [r on:^(id<SOWKeyListener> l, SOWKeySession *s) { [l contentKeySession:s didProvideContentKeyRequest:r]; }];
}

- (void)renewExpiringResponseDataForContentKeyRequest:(id)r {
}

@end

static id make(Class c, SEL s, NSString *system) {
    return [system isEqual:sow_AVContentKeySystemFairPlayStreaming] ? [[SOWKeySession new] autorelease] : nil;
}

static id makeAt(Class c, SEL s, NSString *system, NSURL *u) { return make(c, s, system); }

static id response(Class c, SEL s, NSData *d) {
    SOWKeyResponse *r = [[SOWKeyResponse new] autorelease];
    r->data = [d copy];
    return r;
}

__attribute__((constructor)) static void start(void) {
    Class s = object_getClass(NSClassFromString(@"AVContentKeySession")),
          r = object_getClass(NSClassFromString(@"AVContentKeyResponse"));
    if (!s || !r) return;
    class_replaceMethod(s, sel_getUid("contentKeySessionWithKeySystem:"), (IMP)make, "@@:@");
    class_replaceMethod(s, sel_getUid("contentKeySessionWithKeySystem:storageDirectoryAtURL:"), (IMP)makeAt, "@@:@@");
    class_replaceMethod(r, sel_getUid("contentKeyResponseWithFairPlayStreamingKeyResponseData:"), (IMP)response,
                        "@@:@");
}
