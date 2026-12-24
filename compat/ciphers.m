// What a secure connection offers. Darling's curl and LibreSSL offer everything they know, also RC4, 3DES, Camellia
// and keys without forward secrecy that no browser has used for years. That is less safe, and some sites
// (theguardian.com) answer "Forbidden" to a browser that comes with such a list. Offered are the ones that Safari
// offers as well, the good ones first; TLS 1.3 has a list of its own.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

enum { SSL_CIPHER_LIST = 10083 };

// The beginning of CFNetwork's table of curl's functions
struct curl_table {
    void *(*init)(void);
    int (*setopt)(void *, int, ...);
};

@interface NSURLSessionTask (SOWCurl)
- (struct curl_table *)_curl;
@end
static const char list[] = "ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-ECDSA-CHACHA20-POLY1305:"
                           "ECDHE-RSA-AES256-GCM-SHA384:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-RSA-CHACHA20-POLY1305:"
                           "ECDHE-ECDSA-AES256-SHA:ECDHE-ECDSA-AES128-SHA:ECDHE-RSA-AES256-SHA:ECDHE-RSA-AES128-SHA:"
                           "AES256-GCM-SHA384:AES128-GCM-SHA256:AES256-SHA:AES128-SHA";
static struct curl_table *table;
static void *(*old_init)(void);

static void *init(void) {
    void *c = old_init();
    if (c) table->setopt(c, SSL_CIPHER_LIST, list);
    return c;
}

static void (*old_data)(NSURLSessionTask *, SEL, NSURLRequest *, NSString *), (*old_socket)(NSURLSessionTask *, SEL);

static void prepare(NSURLSessionTask *t) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        struct curl_table *c = [t _curl];
        if (c && c->init && c->setopt) {
            table = c;
            old_init = c->init;
            c->init = init;
        }
    });
}

static void data(NSURLSessionTask *self, SEL s, NSURLRequest *q, NSString *cookies) {
    prepare(self);
    old_data(self, s, q, cookies);
}

static void socket(NSURLSessionTask *self, SEL s) {
    prepare(self);
    old_socket(self, s);
}

__attribute__((constructor)) static void install(void) {
    Class d = objc_getClass("__NSCFURLSessionDataTask"), w = objc_getClass("__NSCFURLSessionWebSocketTask");
    if (![d instancesRespondToSelector:@selector(_curl)]) return;
    Method m = class_getInstanceMethod(d, sel_registerName("_openTransferWithRequest:cookieHeader:"));
    if (m) old_data = (void *)method_setImplementation(m, (IMP)data);
    m = [w instancesRespondToSelector:@selector(_curl)]
            ? class_getInstanceMethod(w, sel_registerName("_openConnection"))
            : NULL;
    if (m) old_socket = (void *)method_setImplementation(m, (IMP)socket);
}
