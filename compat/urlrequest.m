// How WebKit passes requests, credentials and protection spaces between its processes: each object is turned into a
// dictionary and back. The keys and values are the ones in WebKit's Shared/Cocoa/CoreIPCNSURL*.mm.
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <objc/runtime.h>

@interface NSObject (SOWRequestPrivate)
- (id)_propertyForKey:(NSString *)key;
- (void)_setProperty:(id)value forKey:(NSString *)key;
- (NSArray *)_distinguishedNames;
- (void)setAllowsExpensiveNetworkAccess:(BOOL)v;
- (void)setAllowsConstrainedNetworkAccess:(BOOL)v;
@end

static id valueOf(NSDictionary *d, NSString *key, Class c) {
    id v = d[key];
    return [v isKindOfClass:c] ? v : nil;
}

#define NUMBER(d, key) ((NSNumber *)valueOf(d, key, [NSNumber class]))
#define STRING(d, key) ((NSString *)valueOf(d, key, [NSString class]))

// The properties WebKit knows about; it drops any other name with Apple's prefixes anyway.
static NSArray *propertyKeys(void) {
    static NSArray *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = [@[
            @"_kCFHTTPCookiePolicyPropertyIsTopLevelNavigation", @"kCFURLRequestAllowAllPOSTCaching",
            @"_kCFHTTPCookiePolicyPropertySiteForCookies", @"_kCFURLCachePartitionKey", @"WKVeryLowLoadPriority",
            @"NSURLRequestFileProtocolExpectedDevice", @"_kCFURLConnectionPropertyShouldSniff",
            @"kCFURLRequestContentDecoderSkipURLCheck", @"adIdentifier", @"maximumRequestCount",
            @"com.apple.ap.pc.proxy-is-recursive", @"requestType"
        ] retain];
    });
    return keys;
}

// Privacy options: WebKit's key and Darling's property.
static const struct {
    NSString *key, *getter, *setter;
} kFlags[] = {
    {@"privacyProxyFailClosed", @"_privacyProxyFailClosed", @"_setPrivacyProxyFailClosed:"},
    {@"privacyProxyFailClosedForUnreachableNonMainHosts", @"_privacyProxyFailClosedForUnreachableNonMainHosts",
     @"_setPrivacyProxyFailClosedForUnreachableNonMainHosts:"},
    {@"privacyProxyFailClosedForUnreachableHosts", @"_privacyProxyFailClosedForUnreachableHosts",
     @"_setPrivacyProxyFailClosedForUnreachableHosts:"},
    {@"privacyProxyStrictFailClosed", @"_privacyProxyStrictFailClosed", @"_setPrivacyProxyStrictFailClosed:"},
    {@"prohibitPrivacyProxy", @"_prohibitPrivacyProxy", @"_setProhibitPrivacyProxy:"},
    {@"allowPrivateAccessTokensForThirdParty", @"_allowPrivateAccessTokensForThirdParty",
     @"_setAllowPrivateAccessTokensForThirdParty:"},
    {@"useEnhancedPrivacyMode", @"_useEnhancedPrivacyMode", @"_setUseEnhancedPrivacyMode:"},
    {@"blockTrackers", @"_blockTrackers", @"_setBlockTrackers:"},
    {@"isWebSearchContent", @"_isWebSearchContent", @"_setWebSearchContent:"},
    {@"allowOnlyPartitionedCookies", @"_allowOnlyPartitionedCookies", @"_setAllowOnlyPartitionedCookies:"},
};

static BOOL getFlag(id o, NSString *name) {
    SEL s = NSSelectorFromString(name);
    return ((BOOL (*)(id, SEL))[o methodForSelector:s])(o, s);
}

static void setFlag(id o, NSString *name, BOOL v) {
    SEL s = NSSelectorFromString(name);
    ((void (*)(id, SEL, BOOL))[o methodForSelector:s])(o, s, v);
}

@implementation NSURLRequest (SOWSerialise)

- (NSDictionary *)_webKitPropertyListData {
    NSMutableDictionary *d = [NSMutableDictionary dictionary], *properties = [NSMutableDictionary dictionary];
    for (NSString *key in propertyKeys()) {
        id v = [self _propertyForKey:key];
        if (v) properties[key] = v;
    }
    if (properties.count) d[@"protocolProperties"] = properties;
    d[@"isMutable"] = @((BOOL)[self isKindOfClass:[NSMutableURLRequest class]]);
    if (self.URL) d[@"URL"] = self.URL;
    if (self.mainDocumentURL) d[@"mainDocumentURL"] = self.mainDocumentURL;
    d[@"timeout"] = @(self.timeoutInterval);
    d[@"cachePolicy"] = @((unsigned char)self.cachePolicy);
    d[@"shouldHandleHTTPCookies"] = @(self.HTTPShouldHandleCookies);
    // Which values were chosen rather than left at their defaults.
    short flags = 0;
    if (!self.HTTPShouldHandleCookies) flags |= 1 << 1;
    if (self.networkServiceType) flags |= 1 << 2;
    if (!self.allowsCellularAccess) flags |= 1 << 3;
    if (self.cachePolicy) flags |= 1 << 7;
    if (self.timeoutInterval != 60) flags |= 1 << 8;
    d[@"explicitFlags"] = @(flags);
    d[@"allowCellular"] = @(self.allowsCellularAccess);
    d[@"preventsIdleSystemSleep"] = @NO;
    d[@"timeWindowDelay"] = @0.0;
    d[@"timeWindowDuration"] = @0.0;
    d[@"networkServiceType"] = @((unsigned char)self.networkServiceType);
    NSNumber *priority = [self _propertyForKey:@"SOWRequestPriority"];
    d[@"requestPriority"] = priority ?: @(-1);
    d[@"isHTTP"] = @YES;
    if (self.HTTPMethod) d[@"httpMethod"] = self.HTTPMethod;
    if (self.allHTTPHeaderFields) d[@"headerFields"] = self.allHTTPHeaderFields;
    d[@"startTimeoutTime"] = @0.0;
    d[@"requiresShortConnectionTimeout"] = @NO;
    d[@"payloadTransmissionTimeout"] = @0.0;
    d[@"allowedProtocolTypes"] = @((unsigned char)0);
    d[@"allowsExpensiveNetworkAccess"] = @YES;
    d[@"allowsConstrainedNetworkAccess"] = @YES;
    d[@"allowsUCA"] = @NO;
    d[@"assumesHTTP3Capable"] = @NO;
    d[@"attribution"] = @((unsigned char)0);
    for (size_t i = 0; i < sizeof kFlags / sizeof *kFlags; i++)
        if (getFlag(self, kFlags[i].getter)) d[kFlags[i].key] = @YES;
    return d;
}

- (instancetype)_initWithWebKitPropertyListData:(NSDictionary *)d {
    NSURL *url = valueOf(d, @"URL", [NSURL class]);
    NSNumber *timeout = NUMBER(d, @"timeout");
    NSMutableURLRequest *r = [[NSMutableURLRequest alloc] initWithURL:url
                                                          cachePolicy:[NUMBER(d, @"cachePolicy") unsignedCharValue]
                                                      timeoutInterval:timeout ? timeout.doubleValue : 60];
    NSURL *main = valueOf(d, @"mainDocumentURL", [NSURL class]);
    if (main) r.mainDocumentURL = main;
    NSNumber *n;
    if ((n = NUMBER(d, @"shouldHandleHTTPCookies"))) r.HTTPShouldHandleCookies = n.boolValue;
    if ((n = NUMBER(d, @"allowCellular"))) r.allowsCellularAccess = n.boolValue;
    if ((n = NUMBER(d, @"networkServiceType"))) r.networkServiceType = n.unsignedCharValue;
    if ((n = NUMBER(d, @"requestPriority")) && n.intValue >= 0) [r _setProperty:n forKey:@"SOWRequestPriority"];
    NSString *method = STRING(d, @"httpMethod");
    if (method) r.HTTPMethod = method;
    NSDictionary *headers = valueOf(d, @"headerFields", [NSDictionary class]);
    for (NSString *name in headers) {
        id value = headers[name];
        if ([value isKindOfClass:[NSArray class]]) value = [value componentsJoinedByString:@", "];
        [r setValue:value forHTTPHeaderField:name];
    }
    NSDictionary *properties = valueOf(d, @"protocolProperties", [NSDictionary class]);
    for (NSString *key in properties)
        [r _setProperty:properties[key] forKey:key];
    for (size_t i = 0; i < sizeof kFlags / sizeof *kFlags; i++)
        if ((n = NUMBER(d, kFlags[i].key))) setFlag(r, kFlags[i].setter, n.boolValue);
    BOOL mutable = [NUMBER(d, @"isMutable") boolValue];
    [self release];
    if (mutable) return (id)r;
    NSURLRequest *plain = [r copy];
    [r release];
    return (id)plain;
}

@end

// Credentials. Client certificates never cross: WebKit sends only their type.

enum { InternetPassword, ServerTrust, KerberosTicket, ClientCertificate };

@interface NSURLCredential (SOWTrust)
- (SecTrustRef)_trust;
@end

@implementation NSURLCredential (SOWSerialise)

- (NSDictionary *)_webKitPropertyListData {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    // CFNetwork counts none, session, permanent, synchronizable from 1.
    d[@"persistence"] = @((unsigned char)(self.persistence + 1));
    if (self.identity) {
        d[@"type"] = @(ClientCertificate);
        return d;
    }
    if (self.user || self.password) {
        d[@"type"] = @(InternetPassword);
        if (self.user) d[@"user"] = self.user;
        if (self.password) d[@"password"] = self.password;
        return d;
    }
    SecTrustRef trust = [self respondsToSelector:@selector(_trust)] ? [self _trust] : NULL;
    d[@"type"] = @(ServerTrust);
    if (trust) d[@"trust"] = (id)trust;
    return d;
}

- (instancetype)_initWithWebKitPropertyListData:(NSDictionary *)d {
    id trust = d[@"trust"];
    if ([NUMBER(d, @"type") intValue] == ServerTrust && trust) return [self initWithTrust:(SecTrustRef)trust];
    int p = [NUMBER(d, @"persistence") intValue];
    return [self initWithUser:STRING(d, @"user") password:STRING(d, @"password") persistence:p > 0 ? p - 1 : 0];
}

@end

// Protection spaces. Both lists are in the order of WebKit's ProtectionSpaceBase enumerations, which start at 1.

static NSArray *methods(void) {
    return @[
        NSURLAuthenticationMethodDefault, NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest,
        NSURLAuthenticationMethodHTMLForm, NSURLAuthenticationMethodNTLM, NSURLAuthenticationMethodNegotiate,
        NSURLAuthenticationMethodClientCertificate, NSURLAuthenticationMethodServerTrust
    ];
}

static const char kTrust, kNames;

@implementation NSURLProtectionSpace (SOWSerialise)

- (NSDictionary *)_webKitPropertyListData {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    if (self.host) d[@"host"] = self.host;
    d[@"port"] = @((unsigned short)self.port);
    unsigned char type;
    if (self.isProxy) {
        NSString *t = self.proxyType;
        type = [t isEqual:NSURLProtectionSpaceHTTPSProxy]   ? 6
               : [t isEqual:NSURLProtectionSpaceFTPProxy]   ? 7
               : [t isEqual:NSURLProtectionSpaceSOCKSProxy] ? 8
                                                            : 5;
    } else {
        NSString *p = self.protocol;
        type = [p isEqual:NSURLProtectionSpaceHTTPS] ? 2 : [p isEqual:NSURLProtectionSpaceFTP] ? 3 : 1;
    }
    d[@"type"] = @(type);
    if (self.realm) d[@"realm"] = self.realm;
    NSUInteger i = [methods() indexOfObject:self.authenticationMethod ?: @""];
    d[@"scheme"] = @((unsigned char)(i == NSNotFound ? 1 : i + 1));
    if (self.serverTrust) d[@"trust"] = (id)self.serverTrust;
    if (self.distinguishedNames) d[@"distnames"] = self.distinguishedNames;
    return d;
}

- (instancetype)_initWithWebKitPropertyListData:(NSDictionary *)d {
    NSString *host = STRING(d, @"host"), *realm = STRING(d, @"realm");
    NSInteger port = [NUMBER(d, @"port") unsignedShortValue], type = [NUMBER(d, @"type") unsignedCharValue],
              scheme = [NUMBER(d, @"scheme") unsignedCharValue];
    NSString *method = scheme >= 1 && scheme <= 8 ? methods()[scheme - 1] : NSURLAuthenticationMethodDefault;
    if (type >= 5) {
        NSString *proxy = type == 6   ? NSURLProtectionSpaceHTTPSProxy
                          : type == 7 ? NSURLProtectionSpaceFTPProxy
                          : type == 8 ? NSURLProtectionSpaceSOCKSProxy
                                      : NSURLProtectionSpaceHTTPProxy;
        self = [self initWithProxyHost:host port:port type:proxy realm:realm authenticationMethod:method];
    } else {
        self = [self initWithHost:host
                             port:port
                         protocol:type == 2   ? NSURLProtectionSpaceHTTPS
                                  : type == 3 ? NSURLProtectionSpaceFTP
                                              : NSURLProtectionSpaceHTTP
                            realm:realm
             authenticationMethod:method];
    }
    // There is no public way to set these two.
    if (d[@"trust"]) objc_setAssociatedObject(self, &kTrust, d[@"trust"], OBJC_ASSOCIATION_RETAIN);
    if (d[@"distnames"]) objc_setAssociatedObject(self, &kNames, d[@"distnames"], OBJC_ASSOCIATION_RETAIN);
    return self;
}

@end

static SecTrustRef (*gServerTrust)(id, SEL);
static NSArray *(*gNames)(id, SEL);

static SecTrustRef serverTrust(id self, SEL _cmd) {
    id t = objc_getAssociatedObject(self, &kTrust);
    return t                                                                            ? (SecTrustRef)t
           : [[self authenticationMethod] isEqual:NSURLAuthenticationMethodServerTrust] ? gServerTrust(self, _cmd)
                                                                                        : NULL;
}

// Darling's aborts when there are none
static NSArray *distinguishedNames(id self, SEL _cmd) {
    id n = objc_getAssociatedObject(self, &kNames);
    return n
               ?: [[self authenticationMethod] isEqual:NSURLAuthenticationMethodClientCertificate] ? gNames(self, _cmd)
                                                                                                   : nil;
}

__attribute__((constructor)) static void install(void) {
    Class c = [NSURLProtectionSpace class];
    gServerTrust =
        (void *)method_setImplementation(class_getInstanceMethod(c, @selector(serverTrust)), (IMP)serverTrust);
    gNames = (void *)method_setImplementation(class_getInstanceMethod(c, @selector(distinguishedNames)),
                                              (IMP)distinguishedNames);
}

@interface NSMutableURLRequest (SOWUserAgent)
@end

@implementation NSMutableURLRequest (SOWUserAgent)

- (void)setHTTPUserAgent:(NSString *)agent {
    [self setValue:agent forHTTPHeaderField:@"User-Agent"];
}

@end

// macOS puts the user's language on every request that doesn't name one; Darling doesn't. Sites choose their language
// by it, and some turn away a browser that has none.
@interface NSObject (SOWHeaders)
- (struct curl_slist *)_headerListForRequest:(NSURLRequest *)request cookieHeader:(NSString *)cookies;
@end

static struct curl_slist *(*old_headerList)(id, SEL, NSURLRequest *, NSString *);

static struct curl_slist *headerList(id self, SEL s, NSURLRequest *request, NSString *cookies) {
    static NSString *language;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *l = [[[NSLocale preferredLanguages] firstObject] stringByReplacingOccurrencesOfString:@"_"
                                                                                             withString:@"-"]
                          ?: @"en-US",
                 *base = [l componentsSeparatedByString:@"-"][0];
        language = [([l isEqual:base] ? l : [NSString stringWithFormat:@"%@,%@;q=0.9", l, base]) copy];
    });
    if (![request valueForHTTPHeaderField:@"Accept-Language"]) {
        NSMutableURLRequest *r = [[request mutableCopy] autorelease];
        [r setValue:language forHTTPHeaderField:@"Accept-Language"];
        request = r;
    }
    return old_headerList(self, s, request, cookies);
}

__attribute__((constructor)) static void SOWHeaders(void) {
    Method m = class_getInstanceMethod(NSClassFromString(@"__NSCFURLSessionDataTask"),
                                       @selector(_headerListForRequest:cookieHeader:));
    if (m) old_headerList = (void *)method_setImplementation(m, (IMP)headerList);
}
