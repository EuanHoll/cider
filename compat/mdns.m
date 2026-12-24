// Names that hide a computer's address in calls between browsers. A page without the camera's permission may not see
// the address in the home network, so WebKit gives it "<random>.local" and makes that name known on the local network
// (multicast DNS, NetworkMDNSRegister.cpp). Darling's functions for it ask a daemon that does not run.
#include "interpose.h"
#import <Foundation/Foundation.h>
#include <arpa/inet.h>

// From Apple's dns_sd.h
typedef void *DNSServiceRef, *DNSRecordRef;
typedef void (*Registered)(DNSServiceRef, DNSRecordRef, uint32_t flags, int32_t error, void *context);

extern int32_t DNSServiceCreateConnection(DNSServiceRef *), DNSServiceSetDispatchQueue(DNSServiceRef, dispatch_queue_t),
    DNSServiceRegisterRecord(DNSServiceRef, DNSRecordRef *, uint32_t, uint32_t, const char *, uint16_t, uint16_t,
                             uint16_t, const void *, uint32_t, Registered, void *);
extern void DNSServiceRefDeallocate(DNSServiceRef);

// All names of this program: every page's are registered by the same network process, so calls between two pages need
// no network.
static NSMutableDictionary *names;
static NSObject *lock;
static NSMutableSet *ours;

__attribute__((constructor)) static void start(void) {
    names = [NSMutableDictionary new];
    lock = [NSObject new];
    ours = [NSMutableSet new];
}

NSArray *SOWLocalName(NSString *name) {
    NSString *a;
    @synchronized(lock) {
        a = [[names objectForKey:[name lowercaseString]] retain];
    }
    return a ? @[ [a autorelease] ] : @[];
}

@interface SOWNames : NSObject {
@public
    NSMutableArray *mine;
    dispatch_queue_t queue;
}
@end

@implementation SOWNames

- (void)dealloc {
    @synchronized(lock) {
        [names removeObjectsForKeys:mine];
    }
    [mine release];
    if (queue) dispatch_release(queue);
    [super dealloc];
}

@end

// The others are Darling's, and no objects
static SOWNames *own(DNSServiceRef r) {
    @synchronized(lock) {
        return [ours containsObject:[NSValue valueWithPointer:r]] ? r : nil;
    }
}

static int32_t create(DNSServiceRef *r) {
    SOWNames *n = [SOWNames new];
    n->mine = [NSMutableArray new];
    @synchronized(lock) {
        [ours addObject:[NSValue valueWithPointer:n]];
    }
    *r = n;
    return 0;
}

static int32_t setQueue(DNSServiceRef r, dispatch_queue_t q) {
    SOWNames *n = own(r);
    if (!n) return DNSServiceSetDispatchQueue(r, q);
    if (q) dispatch_retain(q);
    if (n->queue) dispatch_release(n->queue);
    n->queue = q;
    return 0;
}

static void drop(DNSServiceRef r) {
    SOWNames *n = own(r);
    if (!n) {
        DNSServiceRefDeallocate(r);
        return;
    }
    @synchronized(lock) {
        [ours removeObject:[NSValue valueWithPointer:n]];
    }
    [n release];
}

static int32_t record(DNSServiceRef r, DNSRecordRef *out, uint32_t flags, uint32_t interface, const char *name,
                      uint16_t type, uint16_t class, uint16_t length, const void *data, uint32_t ttl, Registered done,
                      void *context) {
    SOWNames *n = own(r);
    if (!n)
        return DNSServiceRegisterRecord(r, out, flags, interface, name, type, class, length, data, ttl, done, context);
    // "bad parameter"
    char ip[INET6_ADDRSTRLEN];
    if (!name || !inet_ntop(length == 4 ? AF_INET : AF_INET6, data, ip, sizeof ip)) return -65540;
    NSString *key = [[NSString stringWithUTF8String:name] lowercaseString];
    @synchronized(lock) {
        [names setObject:[NSString stringWithUTF8String:ip] forKey:key];
        [n->mine addObject:key];
    }
    if (out) *out = NULL;
    dispatch_async(n->queue ?: dispatch_get_main_queue(), ^{ done(r, NULL, flags, 0, context); });
    return 0;
}

INTERPOSE(create, DNSServiceCreateConnection);
INTERPOSE(setQueue, DNSServiceSetDispatchQueue);
INTERPOSE(drop, DNSServiceRefDeallocate);
INTERPOSE(record, DNSServiceRegisterRecord);
