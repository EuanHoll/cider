// Pages that ask for a name and a password (HTTP 401). Darling's network code showed what the server sends to those
// who give none; Safari was never asked. It goes the way of a redirect: the first answer is read to its end, then the
// same request is sent again, now with the credentials.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CommonCrypto/CommonDigest.h>

@interface NSURLSessionTask (SOWLogin)
- (void)_redirectDecided:(NSURLRequest *)q response:(NSHTTPURLResponse *)a;
- (void)_finishWithError:(NSError *)e;
- (NSError *)_errorWithCode:(NSInteger)c description:(NSString *)d;

// The session's
- (id)_delegateForTask:(NSURLSessionTask *)t respondingTo:(SEL)s;
- (void)_addDelegateBlock:(void (^)(void))b;

@end

@interface SOWSender : NSObject <NSURLAuthenticationChallengeSender>
@end

@implementation SOWSender // the older way to answer; a session takes a block

- (void)useCredential:(NSURLCredential *)c forAuthenticationChallenge:(NSURLAuthenticationChallenge *)a {
}

- (void)continueWithoutCredentialForAuthenticationChallenge:(NSURLAuthenticationChallenge *)a {
}

- (void)cancelAuthenticationChallenge:(NSURLAuthenticationChallenge *)a {
}

@end

static NSString *const kinds[] = {@"digest", @"basic"};
static char askKey, countKey;

// name="value", name=value
static NSDictionary *fields(NSString *s) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    NSRegularExpression *e = [NSRegularExpression
        regularExpressionWithPattern:@"([A-Za-z0-9_-]+)\\s*=\\s*(?:\"((?:[^\"\\\\]|\\\\.)*)\"|([^\\s,\"]+))"
                             options:0
                               error:NULL];
    for (NSTextCheckingResult *r in [e matchesInString:s options:0 range:NSMakeRange(0, s.length)]) {
        NSRange v = [r rangeAtIndex:2];
        BOOL quoted = v.location != NSNotFound;
        if (!quoted) v = [r rangeAtIndex:3];
        NSString *k = [[s substringWithRange:[r rangeAtIndex:1]] lowercaseString], *t = [s substringWithRange:v];
        if (quoted) {
            t = [[t stringByReplacingOccurrencesOfString:@"\\\""
                                              withString:@"\""] stringByReplacingOccurrencesOfString:@"\\\\"
                                                                                          withString:@"\\"];
        }
        if (!d[k]) d[k] = t;
    }
    return d;
}

// The best kind that this can answer, or nil
static NSDictionary *question(NSHTTPURLResponse *a) {
    if (a.statusCode != 401) return nil;
    NSString *h = nil;
    for (NSString *k in a.allHeaderFields)
        if ([k caseInsensitiveCompare:@"WWW-Authenticate"] == NSOrderedSame) h = a.allHeaderFields[k];
    if (!h) return nil;
    for (int i = 0; i < 2; i++) {
        NSRegularExpression *e = [NSRegularExpression
            regularExpressionWithPattern:[NSString stringWithFormat:@"(?:^|,)\\s*%@(?:\\s+(.*))?$", kinds[i]]
                                 options:NSRegularExpressionCaseInsensitive |
                                         NSRegularExpressionDotMatchesLineSeparators
                                   error:NULL];
        NSTextCheckingResult *r = [e firstMatchInString:h options:0 range:NSMakeRange(0, h.length)];
        if (!r) continue;
        NSRange rest = [r rangeAtIndex:1];
        NSMutableDictionary *d =
            [[fields(rest.location == NSNotFound ? @"" : [h substringWithRange:rest]) mutableCopy] autorelease];
        d[@"kind"] = kinds[i];
        NSString *how = [d[@"algorithm"] uppercaseString], *qop = d[@"qop"];
        if (i == 0 &&
            (!d[@"nonce"] || (how && ![@[ @"MD5", @"SHA-256" ] containsObject:how]) ||
             (qop && ![[[qop lowercaseString]
                         componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@", "]]
                         containsObject:@"auth"])))
            continue;
        return d;
    }
    return nil;
}

static NSString *hash(NSString *s, BOOL sha) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char h[32];
    int n = sha ? 32 : 16;
    if (sha)
        CC_SHA256(d.bytes, (CC_LONG)d.length, h);
    else
        CC_MD5(d.bytes, (CC_LONG)d.length, h);
    NSMutableString *r = [NSMutableString string];
    for (int i = 0; i < n; i++)
        [r appendFormat:@"%02x", h[i]];
    return r;
}

static NSString *quote(NSString *s) {
    return [[s stringByReplacingOccurrencesOfString:@"\\"
                                         withString:@"\\\\"] stringByReplacingOccurrencesOfString:@"\""
                                                                                       withString:@"\\\""];
}

static NSString *answer(NSDictionary *d, NSURLCredential *c, NSURLRequest *q) {
    NSString *user = c.user ?: @"", *word = c.password ?: @"";
    if ([user rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet]].length) return nil;
    if ([d[@"kind"] isEqual:@"basic"]) {
        return [@"Basic "
            stringByAppendingString:[[[NSString stringWithFormat:@"%@:%@", user, word]
                                        dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0]];
    }
    NSURLComponents *u = [NSURLComponents componentsWithURL:q.URL resolvingAgainstBaseURL:YES];
    NSString *path = u.percentEncodedPath.length ? u.percentEncodedPath : @"/";
    if (u.percentEncodedQuery) path = [path stringByAppendingFormat:@"?%@", u.percentEncodedQuery];
    BOOL sha = [[d[@"algorithm"] uppercaseString] isEqual:@"SHA-256"];
    NSString *realm = d[@"realm"] ?: @"",
             *mine = [[[NSUUID UUID].UUIDString stringByReplacingOccurrencesOfString:@"-"
                                                                          withString:@""] substringToIndex:16];
    NSString *one = hash([NSString stringWithFormat:@"%@:%@:%@", user, realm, word], sha),
             *two = hash([NSString stringWithFormat:@"%@:%@", q.HTTPMethod ?: @"GET", path], sha),
             *r = d[@"qop"]
                      ? hash([NSString stringWithFormat:@"%@:%@:00000001:%@:auth:%@", one, d[@"nonce"], mine, two], sha)
                      : hash([NSString stringWithFormat:@"%@:%@:%@", one, d[@"nonce"], two], sha);
    NSMutableString *s = [NSMutableString
        stringWithFormat:@"Digest username=\"%@\", realm=\"%@\", nonce=\"%@\", uri=\"%@\", response=\"%@\"",
                         quote(user), quote(realm), quote(d[@"nonce"]), path, r];
    if (d[@"algorithm"]) [s appendFormat:@", algorithm=%@", d[@"algorithm"]];
    if (d[@"opaque"]) [s appendFormat:@", opaque=\"%@\"", quote(d[@"opaque"])];
    if (d[@"qop"]) [s appendFormat:@", qop=auth, nc=00000001, cnonce=\"%@\"", mine];
    return s;
}

static Ivar iSession, iRequest, iResponse;
static void (*perform)(void (^)(void));
static id (*old_redirect)(id, SEL, NSHTTPURLResponse *);

static id redirect(NSURLSessionTask *self, SEL s, NSHTTPURLResponse *a) {
    id r = old_redirect(self, s, a);
    if (r) return r;
    NSDictionary *d = question(a);
    if (!d || ![object_getIvar(self, iSession)
                  _delegateForTask:self
                      respondingTo:@selector(URLSession:task:didReceiveChallenge:completionHandler:)])
        return nil;
    objc_setAssociatedObject(self, &askKey, d, OBJC_ASSOCIATION_RETAIN);
    return [[self.currentRequest copy] autorelease];
}

static void (*old_follow)(id, SEL);

static void follow(NSURLSessionTask *self, SEL s) {
    NSDictionary *d = [[objc_getAssociatedObject(self, &askKey) retain] autorelease];
    if (!d) return old_follow(self, s);
    objc_setAssociatedObject(self, &askKey, nil, OBJC_ASSOCIATION_RETAIN);
    NSURLRequest *q = [object_getIvar(self, iRequest) autorelease];
    NSHTTPURLResponse *a = [object_getIvar(self, iResponse) autorelease];
    object_setIvar(self, iRequest, nil);
    object_setIvar(self, iResponse, nil);
    id session = object_getIvar(self, iSession),
       delegate = [session _delegateForTask:self
                               respondingTo:@selector(URLSession:task:didReceiveChallenge:completionHandler:)];
    int before = [objc_getAssociatedObject(self, &countKey) intValue];
    if (!delegate || before > 20) return [self _redirectDecided:nil response:a];
    NSURL *u = q.URL;
    BOOL safe = [u.scheme.lowercaseString isEqual:@"https"];
    NSURLProtectionSpace *p = [[[NSURLProtectionSpace alloc]
                initWithHost:u.host
                        port:u.port ? u.port.integerValue
                             : safe ? 443
                                    : 80
                    protocol:safe ? NSURLProtectionSpaceHTTPS : NSURLProtectionSpaceHTTP
                       realm:d[@"realm"]
        authenticationMethod:[d[@"kind"] isEqual:@"basic"] ? NSURLAuthenticationMethodHTTPBasic
                                                           : NSURLAuthenticationMethodHTTPDigest] autorelease];
    NSURLAuthenticationChallenge *c =
        [[[NSURLAuthenticationChallenge alloc] initWithProtectionSpace:p
                                                    proposedCredential:nil
                                                  previousFailureCount:before
                                                       failureResponse:a
                                                                 error:nil
                                                                sender:[[SOWSender new] autorelease]] autorelease];
    [session _addDelegateBlock:^{
        [delegate URLSession:session
                           task:self
            didReceiveChallenge:c
              completionHandler:^(NSURLSessionAuthChallengeDisposition what, NSURLCredential *with) {
                  [with retain];
                  perform(^{
                      NSString *say =
                          what == NSURLSessionAuthChallengeUseCredential && with.user ? answer(d, with, q) : nil;
                      [with release];
                      if (what == NSURLSessionAuthChallengeCancelAuthenticationChallenge)
                          return [self _finishWithError:[self _errorWithCode:NSURLErrorCancelled description:nil]];
                      if (!say) return [self _redirectDecided:nil response:a];
                      objc_setAssociatedObject(self, &countKey, @(before + 1), OBJC_ASSOCIATION_RETAIN);
                      NSMutableURLRequest *again = [[q mutableCopy] autorelease];
                      [again setValue:say forHTTPHeaderField:@"Authorization"];
                      [self _redirectDecided:again response:a];
                  });
              }];
    }];
}

extern void _NSURLSessionCurlPerform(void (^)(void)) __attribute__((weak_import));

__attribute__((constructor)) static void SOWInstallLogin(void) {
    Class c = objc_getClass("__NSCFURLSessionDataTask");
    Method r = class_getInstanceMethod(c, sel_registerName("_redirectRequestForResponse:")),
           f = class_getInstanceMethod(c, sel_registerName("_followRedirect"));
    perform = _NSURLSessionCurlPerform;
    iSession = class_getInstanceVariable(c, "_session");
    iRequest = class_getInstanceVariable(c, "_redirectRequest");
    iResponse = class_getInstanceVariable(c, "_redirectResponse");
    if (!r || !f || !perform || !iSession || !iRequest || !iResponse) return;
    old_redirect = (void *)method_setImplementation(r, (IMP)redirect);
    old_follow = (void *)method_setImplementation(f, (IMP)follow);
}
