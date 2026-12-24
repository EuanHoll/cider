// The parts of Apple's Network framework that calls between browsers (WebRTC) need and Darling only has as empty
// functions: a UDP port that listens and sends from the same number, looking up names, and which network a connection
// uses. WebKit's network process (NetworkRTCUDPSocketCocoa.mm, DNSResolveQueueCFNet.mm) is the only user. TCP and TLS
// connections, with their checks of certificates, are Darling's own.
//
// Apple has one "listener" for each port and one "connection" for each computer that it talks to. Here all of them
// share the listener's one socket, and what arrives is given to the connection with the sender's address, or to a new
// one. Objects are plain Objective-C ones; the ones of Darling's pass through.
#include "interpose.h"
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netdb.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

typedef void (^State)(int state, id error);
typedef void (^Receive)(dispatch_data_t data, id context, bool complete, id error);
typedef void (^Sent)(id error);

enum { ListenerReady = 2, ListenerFailed, ListenerCancelled };

enum { LinkReady = 3, LinkFailed, LinkCancelled };

extern id nw_listener_create(id), nw_connection_create(id, id), nw_connection_copy_endpoint(id),
    nw_connection_copy_current_path(id), nw_path_copy_interface(id), nw_interface_create_with_name(const char *),
    nw_endpoint_create_host(const char *, const char *), nw_endpoint_create_address(const struct sockaddr *),
    nw_content_context_create(const char *), nw_endpoint_create_host_with_numeric_port(const char *, uint16_t),
    nw_path_create_evaluator_for_endpoint(id, id), nw_path_evaluator_copy_path(id), nw_resolver_create_with_path(id),
    nw_array_get_object_at_index(id, size_t);
extern void nw_listener_set_queue(id, dispatch_queue_t), nw_listener_set_state_changed_handler(id, State),
    nw_listener_set_new_connection_handler(id, void (^)(id)), nw_listener_start(id), nw_listener_cancel(id),
    nw_connection_set_queue(id, dispatch_queue_t), nw_connection_set_state_changed_handler(id, State),
    nw_connection_start(id), nw_connection_cancel(id), nw_connection_send(id, dispatch_data_t, id, bool, Sent),
    nw_connection_receive(id, uint32_t, uint32_t, Receive), nw_parameters_set_local_endpoint(id, id),
    nw_parameters_allow_sharing_port_with_listener(id, id), nw_path_enumerate_interfaces(id, bool (^)(id)),
    nw_resolver_set_update_handler(id, dispatch_queue_t, void (^)(int, id)), nw_resolver_cancel(id);
extern uint16_t nw_listener_get_port(id), nw_endpoint_get_port(id);
extern const char *nw_endpoint_get_hostname(id);
extern const struct sockaddr *nw_endpoint_get_address(id);
extern int nw_error_get_error_code(id), nw_error_get_error_domain(id);
extern bool nw_content_context_get_is_final(id);
extern size_t nw_array_get_count(id);

@interface SOWNetworkError : NSObject {
@public
    int code;
}
@end

@implementation SOWNetworkError
@end

static id errorOf(int code) {
    if (!code) return nil;
    SOWNetworkError *e = [[SOWNetworkError new] autorelease];
    e->code = code;
    return e;
}

static int my_nw_error_get_error_code(id e) {
    return [e class] == [SOWNetworkError class] ? ((SOWNetworkError *)e)->code : e ? nw_error_get_error_code(e) : 0;
}

// 1: errno's numbers
static int my_nw_error_get_error_domain(id e) {
    return [e class] == [SOWNetworkError class] ? 1 : e ? nw_error_get_error_domain(e) : 0;
}

static id context(void) {
    static id c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = nw_content_context_create("datagram"); });
    return c;
}

// There is none beside an error, and WebKit asks all the same
static bool my_nw_content_context_get_is_final(id c) { return c && nw_content_context_get_is_final(c); }

// ---- addresses ----
static BOOL parse(const char *host, uint16_t port, struct sockaddr_storage *to) {
    memset(to, 0, sizeof *to);
    struct sockaddr_in *v4 = (void *)to;
    struct sockaddr_in6 *v6 = (void *)to;
    if (!host) return NO;
    if (inet_pton(AF_INET, host, &v4->sin_addr) == 1) {
        v4->sin_family = AF_INET;
        v4->sin_len = sizeof *v4;
        v4->sin_port = htons(port);
        return YES;
    }
    char plain[64];
    const char *zone = strchr(host, '%');
    snprintf(plain, sizeof plain, "%.*s", zone ? (int)(zone - host) : 63, host);
    memset(to, 0, sizeof *to);
    if (inet_pton(AF_INET6, plain, &v6->sin6_addr) != 1) return NO;
    v6->sin6_family = AF_INET6;
    v6->sin6_len = sizeof *v6;
    v6->sin6_port = htons(port);
    if (zone) v6->sin6_scope_id = if_nametoindex(zone + 1) ?: atoi(zone + 1);
    return YES;
}

// Only what tells two senders apart
static NSData *keyOf(const struct sockaddr *a) {
    struct {
        uint16_t family, port;
        uint8_t ip[16];
    } k = {a->sa_family};

    if (a->sa_family == AF_INET) {
        k.port = ((struct sockaddr_in *)a)->sin_port;
        memcpy(k.ip, &((struct sockaddr_in *)a)->sin_addr, 4);
    } else {
        k.port = ((struct sockaddr_in6 *)a)->sin6_port;
        memcpy(k.ip, &((struct sockaddr_in6 *)a)->sin6_addr, 16);
    }
    return [NSData dataWithBytes:&k length:sizeof k];
}

static id my_nw_endpoint_create_host_with_numeric_port(const char *host, uint16_t port) {
    char p[8];
    snprintf(p, sizeof p, "%u", port);
    return nw_endpoint_create_host(host ?: "", p);
}

// ---- a UDP port and what is sent and received there ----
@class SOWLink;

@interface SOWPort : NSObject {
@public
    int fd;
    uint16_t number;
    BOOL over;
    dispatch_queue_t io, queue;
    dispatch_source_t source;
    NSMutableDictionary *links;
    struct sockaddr_storage local;
    State state;
    void (^fresh)(id);
}
@end

@interface SOWLink : NSObject {
@public
    SOWPort *port;
    id endpoint;
    NSData *key;
    struct sockaddr_storage to;
    dispatch_queue_t queue;
    NSMutableArray *waiting;
    Receive receive;
    State state;
    BOOL over;
}
@end

static void tell(dispatch_queue_t q, State s, int state, int code) {
    if (q && s) {
        id e = errorOf(code);
        dispatch_async(q, ^{ s(state, e); });
    }
}

@implementation SOWLink

- (void)dealloc {
    [port release];
    [endpoint release];
    [key release];
    [waiting release];
    [receive release];
    [state release];
    if (queue) dispatch_release(queue);
    [super dealloc];
}

// A packet; WebKit asks for each one by itself
- (void)took:(dispatch_data_t)d {
    Receive r = nil;
    dispatch_queue_t q = nil;
    @synchronized(self) {
        if (over) return;
        // The rest is lost, as in a full socket
        if (receive && queue) {
            r = receive;
            receive = nil;
            q = queue;
        } else if ([waiting count] < 2000) {
            [waiting addObject:(id)d];
        }
    }
    if (r) {
        dispatch_async(q, ^{ r(d, context(), true, nil); });
        [r release];
    }
}

- (void)next:(Receive)r {
    id d = nil;
    dispatch_queue_t q;
    r = [r copy];
    @synchronized(self) {
        q = queue;
        if (over || !q) {
            [r release];
            return;
        }
        if ([waiting count]) {
            d = [[waiting objectAtIndex:0] retain];
            [waiting removeObjectAtIndex:0];
        } else {
            [receive release];
            receive = r;
            return;
        }
    }
    dispatch_async(q, ^{ r((dispatch_data_t)d, context(), true, nil); });
    [r release];
    [d release];
}

// What waits to receive holds on to this object, so it has to go
- (void)end:(BOOL)say {
    Receive r;
    State s;
    @synchronized(self) {
        if (over) return;
        over = YES;
        r = receive;
        receive = nil;
        s = state;
        state = nil;
        [waiting removeAllObjects];
    }
    if (say) tell(queue, s, LinkCancelled, 0);
    [r release];
    [s release];
}

@end

static SOWLink *linkTo(SOWPort *p, const struct sockaddr *a, id endpoint) {
    SOWLink *l = [SOWLink new];
    l->port = [p retain];
    l->endpoint = [endpoint retain];
    l->waiting = [NSMutableArray new];
    if (a) {
        l->key = [keyOf(a) retain];
        memcpy(&l->to, a, a->sa_len);
    }
    return l;
}

@implementation SOWPort

- (void)dealloc {
    if (fd >= 0) close(fd);
    [links release];
    [state release];
    [fresh release];
    dispatch_release(io);
    if (queue) dispatch_release(queue);
    [super dealloc];
}

- (void)arrived {
    char *b = malloc(65536);
    for (int i = 0; i < 200; i++) {
        struct sockaddr_storage from;
        socklen_t n = sizeof from;
        ssize_t k = recvfrom(fd, b, 65536, 0, (struct sockaddr *)&from, &n);
        if (k < 0) {
            if (errno == EINTR) continue;
            break;
        }
        from.ss_len = from.ss_family == AF_INET ? sizeof(struct sockaddr_in) : sizeof(struct sockaddr_in6);
        NSData *key = keyOf((struct sockaddr *)&from);
        SOWLink *l;
        void (^f)(id) = nil;
        @synchronized(self) {
            if (over) break;
            l = [[links objectForKey:key] retain];
            if (!l && fresh && queue) {
                id e = nw_endpoint_create_address((struct sockaddr *)&from);
                l = linkTo(self, (struct sockaddr *)&from, e);
                [e release];
                [links setObject:l forKey:key];
                f = [[fresh retain] autorelease];
            }
        }
        dispatch_data_t d = dispatch_data_create(b, k, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        [l took:d];
        dispatch_release(d);
        if (f) dispatch_async(queue, ^{ f(l); });
        [l release];
    }
    free(b);
}

- (void)start {
    BOOL six = local.ss_family == AF_INET6;
    int one = 1, size = 1 << 20, e = 0;
    fd = socket(six ? AF_INET6 : AF_INET, SOCK_DGRAM, 0);
    if (fd >= 0) {
        fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        if (six) setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, sizeof one);
        // A picture's packets come all at once
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, sizeof size);
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, sizeof size);
        struct sockaddr_storage a;
        socklen_t n = sizeof a;
        if (bind(fd, (struct sockaddr *)&local, local.ss_len) || getsockname(fd, (struct sockaddr *)&a, &n)) {
            e = errno;
            close(fd);
            fd = -1;
        } else {
            number = ntohs(six ? ((struct sockaddr_in6 *)&a)->sin6_port : ((struct sockaddr_in *)&a)->sin_port);
        }
    } else {
        e = errno;
    }
    if (fd < 0) {
        tell(queue, state, ListenerFailed, e ?: EADDRNOTAVAIL);
        return;
    }
    source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, io);
    dispatch_source_set_event_handler(source, ^{ [self arrived]; });
    dispatch_resume(source);
    tell(queue, state, ListenerReady, 0);
}

- (void)cancel {
    NSArray *all;
    dispatch_source_t s;
    State told;
    void (^f)(id);
    @synchronized(self) {
        if (over) return;
        over = YES;
        all = [[links allValues] retain];
        [links removeAllObjects];
        s = source;
        source = nil;
        told = state;
        state = nil;
        f = fresh;
        fresh = nil;
    }
    for (SOWLink *l in all)
        [l end:NO];
    [all release];
    if (s) {
        int its = fd;
        dispatch_source_set_cancel_handler(s, ^{
            @synchronized(self) {
                close(its);
                fd = -1;
            }
        });
        dispatch_source_cancel(s);
        dispatch_release(s);
    }
    tell(queue, told, ListenerCancelled, 0);
    [told release];
    [f release];
}

@end

// ---- the functions ----
static char localKey, shareKey;

static void my_nw_parameters_set_local_endpoint(id p, id e) {
    if (p) objc_setAssociatedObject(p, &localKey, e, OBJC_ASSOCIATION_RETAIN);
}

static void my_nw_parameters_allow_sharing_port_with_listener(id p, id l) {
    if (p) objc_setAssociatedObject(p, &shareKey, l, OBJC_ASSOCIATION_RETAIN);
}

static id my_nw_listener_create(id p) {
    SOWPort *l = [SOWPort new];
    id e = objc_getAssociatedObject(p, &localKey);
    l->fd = -1;
    l->io = dispatch_queue_create("webrtc port", DISPATCH_QUEUE_SERIAL);
    l->links = [NSMutableDictionary new];
    if (!e || !parse(nw_endpoint_get_hostname(e), nw_endpoint_get_port(e), &l->local)) parse("0.0.0.0", 0, &l->local);
    return l;
}

static void my_nw_listener_set_queue(id l, dispatch_queue_t q) {
    SOWPort *p = l;
    if (!p || p->queue) return;
    dispatch_retain(q);
    p->queue = q;
}

static void my_nw_listener_set_state_changed_handler(id l, State s) {
    SOWPort *p = l;
    if (!p) return;
    s = [s copy];
    @synchronized(p) {
        State o = p->state;
        p->state = s;
        s = o;
    }
    [s release];
}

static void my_nw_listener_set_new_connection_handler(id l, void (^f)(id)) {
    SOWPort *p = l;
    if (!p) return;
    f = [f copy];
    @synchronized(p) {
        void (^o)(id) = p->fresh;
        p->fresh = f;
        f = o;
    }
    [f release];
}

static void my_nw_listener_start(id l) { [(SOWPort *)l start]; }

static void my_nw_listener_cancel(id l) { [(SOWPort *)l cancel]; }

static uint16_t my_nw_listener_get_port(id l) { return l ? ((SOWPort *)l)->number : 0; }

#define LINK(c) ([(c) class] == [SOWLink class])

static id my_nw_connection_create(id endpoint, id parameters) {
    SOWPort *p = parameters ? objc_getAssociatedObject(parameters, &shareKey) : nil;
    if (!p) return nw_connection_create(endpoint, parameters);
    struct sockaddr_storage to;
    const struct sockaddr *a = nw_endpoint_get_address(endpoint);
    if (!a && parse(nw_endpoint_get_hostname(endpoint), nw_endpoint_get_port(endpoint), &to))
        a = (struct sockaddr *)&to;
    // For a name instead of an address nothing is sent: WebKit looks names up before
    SOWLink *l = linkTo(p, a, endpoint);
    if (l->key) {
        @synchronized(p) {
            if (!p->over) [p->links setObject:l forKey:l->key];
        }
    }
    return l;
}

static id my_nw_connection_copy_endpoint(id c) {
    return LINK(c) ? [((SOWLink *)c)->endpoint retain] : nw_connection_copy_endpoint(c);
}

static void my_nw_connection_set_queue(id c, dispatch_queue_t q) {
    if (!LINK(c)) return nw_connection_set_queue(c, q);
    SOWLink *l = c;
    dispatch_retain(q);
    @synchronized(l) {
        if (!l->queue) {
            l->queue = q;
            q = nil;
        }
    }
    if (q) dispatch_release(q);
}

static void my_nw_connection_set_state_changed_handler(id c, State s) {
    if (!LINK(c)) return nw_connection_set_state_changed_handler(c, s);
    SOWLink *l = c;
    s = [s copy];
    @synchronized(l) {
        State o = l->state;
        l->state = s;
        s = o;
    }
    [s release];
}

static void my_nw_connection_start(id c) {
    if (!LINK(c)) return nw_connection_start(c);
    tell(((SOWLink *)c)->queue, ((SOWLink *)c)->state, LinkReady, 0);
}

static void my_nw_connection_cancel(id c) {
    if (!LINK(c)) return nw_connection_cancel(c);
    SOWLink *l = c;
    if (l->key) {
        @synchronized(l->port) {
            if ([l->port->links objectForKey:l->key] == l) {
                [[l retain] autorelease];
                [l->port->links removeObjectForKey:l->key];
            }
        }
    }
    [l end:YES];
}

static void my_nw_connection_send(id c, dispatch_data_t d, id with, bool complete, Sent sent) {
    if (!LINK(c)) return nw_connection_send(c, d, with, complete, sent);
    SOWLink *l = c;
    int e = 0;
    const void *b = NULL;
    size_t n = 0;
    dispatch_data_t whole = d ? dispatch_data_create_map(d, &b, &n) : nil;
    // A full socket loses it, as the line would
    @synchronized(l->port) {
        if (l->over || l->port->over || l->port->fd < 0 || !l->key)
            e = ECANCELED;
        else if (sendto(l->port->fd, b, n, 0, (struct sockaddr *)&l->to, l->to.ss_len) < 0)
            e = errno;
    }
    if (whole) dispatch_release(whole);
    if (sent && l->queue) {
        id error = errorOf(e);
        dispatch_async(l->queue, ^{ sent(error); });
    }
}

static void my_nw_connection_receive(id c, uint32_t least, uint32_t most, Receive r) {
    if (LINK(c))
        [(SOWLink *)c next:r];
    else
        nw_connection_receive(c, least, most, r);
}

// ---- which network a connection uses: a path here is only that ----
@interface SOWPath : NSObject {
@public
    id interface, endpoint;
}
@end

@implementation SOWPath

- (void)dealloc {
    [interface release];
    [endpoint release];
    [super dealloc];
}

@end

// The one with the socket's own address; without a socket, the one that leads to the internet (nothing is sent)
static id interfaceOf(int s) {
    struct sockaddr_storage a;
    socklen_t n = sizeof a;
    int own = -1;
    id r = nil;
    if (s < 0) {
        struct sockaddr_storage far;
        parse("8.8.8.8", 53, &far);
        s = own = socket(AF_INET, SOCK_DGRAM, 0);
        if (own < 0 || connect(own, (struct sockaddr *)&far, far.ss_len)) {
            if (own >= 0) close(own);
            return nil;
        }
    }
    struct ifaddrs *all = NULL;
    if (!getsockname(s, (struct sockaddr *)&a, &n) && !getifaddrs(&all)) {
        for (struct ifaddrs *i = all; i && !r; i = i->ifa_next) {
            if (i->ifa_addr && i->ifa_addr->sa_family == a.ss_family) {
                BOOL same = a.ss_family == AF_INET ? ((struct sockaddr_in *)&a)->sin_addr.s_addr ==
                                                         ((struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr
                                                   : !memcmp(&((struct sockaddr_in6 *)&a)->sin6_addr,
                                                             &((struct sockaddr_in6 *)i->ifa_addr)->sin6_addr, 16);
                if (same) r = nw_interface_create_with_name(i->ifa_name);
            }
        }
    }
    if (all) freeifaddrs(all);
    if (own >= 0) close(own);
    return r;
}

static id my_nw_connection_copy_current_path(id c) {
    SOWPath *p = [SOWPath new];
    int s = -1;
    Ivar v = c && !LINK(c) ? class_getInstanceVariable([c class], "fd") : NULL;
    if (v) s = *(int *)((char *)c + ivar_getOffset(v));
    if (LINK(c)) s = ((SOWLink *)c)->port->fd;
    p->interface = interfaceOf(s) ?: interfaceOf(-1);
    return p;
}

static id my_nw_path_copy_interface(id p) {
    if (!p) return nil;
    if ([p class] == [SOWPath class]) return [((SOWPath *)p)->interface retain];
    __block id first = nil;
    nw_path_enumerate_interfaces(p, ^bool(id i) {
        first = [i retain];
        return false;
    });
    return first;
}

// ---- names: endpoint -> "evaluator" -> path -> resolver, as WebCore goes about it ----
@interface SOWResolver : NSObject {
@public
    id endpoint;
    void (^done)(int, id);
    BOOL over;
}
@end

@implementation SOWResolver

- (void)dealloc {
    [endpoint release];
    [done release];
    [super dealloc];
}

@end

static id my_nw_path_create_evaluator_for_endpoint(id e, id parameters) {
    SOWPath *p = [SOWPath new];
    p->endpoint = [e retain];
    return p;
}

static id my_nw_path_evaluator_copy_path(id e) { return [e class] == [SOWPath class] ? [e retain] : nil; }

static id my_nw_resolver_create_with_path(id p) {
    SOWResolver *r = [SOWResolver new];
    if ([p class] == [SOWPath class]) r->endpoint = [((SOWPath *)p)->endpoint retain];
    return r;
}

extern NSArray *SOWLocalName(NSString *name); // mdns.m: addresses, as text

static void my_nw_resolver_set_update_handler(id object, dispatch_queue_t q, void (^done)(int, id)) {
    SOWResolver *r = object;
    if (!r || !done) return;
    @synchronized(r) {
        if (r->done || r->over) return;
        r->done = [done copy];
    }
    NSString *name = r->endpoint ? [NSString stringWithUTF8String:nw_endpoint_get_hostname(r->endpoint) ?: ""] : @"";
    [r retain];
    dispatch_retain(q);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSMutableArray *found = [NSMutableArray new];
            struct sockaddr_storage a;
            struct addrinfo hints = {.ai_socktype = SOCK_STREAM}, *list = NULL;
            if ([[name lowercaseString] hasSuffix:@".local"]) {
                for (NSString *t in SOWLocalName(name)) {
                    if (parse([t UTF8String], 0, &a)) {
                        id e = nw_endpoint_create_address((struct sockaddr *)&a);
                        [found addObject:e];
                        [e release];
                    }
                }
            } else if ([name length] && !getaddrinfo([name UTF8String], NULL, &hints, &list)) {
                for (struct addrinfo *i = list; i; i = i->ai_next) {
                    if (i->ai_family == AF_INET || i->ai_family == AF_INET6) {
                        id e = nw_endpoint_create_address(i->ai_addr);
                        [found addObject:e];
                        [e release];
                    }
                }
                freeaddrinfo(list);
            }
            // 2: complete
            dispatch_async(q, ^{
                void (^f)(int, id);
                @synchronized(r) {
                    f = [r->done copy];
                }
                if (f) f(2, found);
                [f release];
                [found release];
                [r release];
                dispatch_release(q);
            });
        }
    });
}

static void my_nw_resolver_cancel(id object) {
    SOWResolver *r = object;
    if (!r) return;
    void (^f)(int, id);
    @synchronized(r) {
        r->over = YES;
        f = r->done;
        r->done = nil;
    }
    [f release];
}

static size_t my_nw_array_get_count(id a) {
    return [a isKindOfClass:[NSArray class]] ? [a count] : a ? nw_array_get_count(a) : 0;
}

static id my_nw_array_get_object_at_index(id a, size_t i) {
    return [a isKindOfClass:[NSArray class]] ? [a objectAtIndex:i] : a ? nw_array_get_object_at_index(a, i) : nil;
}

INTERPOSE(my_nw_error_get_error_code, nw_error_get_error_code);
INTERPOSE(my_nw_error_get_error_domain, nw_error_get_error_domain);
INTERPOSE(my_nw_content_context_get_is_final, nw_content_context_get_is_final);
INTERPOSE(my_nw_endpoint_create_host_with_numeric_port, nw_endpoint_create_host_with_numeric_port);
INTERPOSE(my_nw_parameters_set_local_endpoint, nw_parameters_set_local_endpoint);
INTERPOSE(my_nw_parameters_allow_sharing_port_with_listener, nw_parameters_allow_sharing_port_with_listener);
INTERPOSE(my_nw_listener_create, nw_listener_create);
INTERPOSE(my_nw_listener_set_queue, nw_listener_set_queue);
INTERPOSE(my_nw_listener_set_state_changed_handler, nw_listener_set_state_changed_handler);
INTERPOSE(my_nw_listener_set_new_connection_handler, nw_listener_set_new_connection_handler);
INTERPOSE(my_nw_listener_start, nw_listener_start);
INTERPOSE(my_nw_listener_cancel, nw_listener_cancel);
INTERPOSE(my_nw_listener_get_port, nw_listener_get_port);
INTERPOSE(my_nw_connection_create, nw_connection_create);
INTERPOSE(my_nw_connection_copy_endpoint, nw_connection_copy_endpoint);
INTERPOSE(my_nw_connection_set_queue, nw_connection_set_queue);
INTERPOSE(my_nw_connection_set_state_changed_handler, nw_connection_set_state_changed_handler);
INTERPOSE(my_nw_connection_start, nw_connection_start);
INTERPOSE(my_nw_connection_cancel, nw_connection_cancel);
INTERPOSE(my_nw_connection_send, nw_connection_send);
INTERPOSE(my_nw_connection_receive, nw_connection_receive);
INTERPOSE(my_nw_connection_copy_current_path, nw_connection_copy_current_path);
INTERPOSE(my_nw_path_copy_interface, nw_path_copy_interface);
INTERPOSE(my_nw_path_create_evaluator_for_endpoint, nw_path_create_evaluator_for_endpoint);
INTERPOSE(my_nw_path_evaluator_copy_path, nw_path_evaluator_copy_path);
INTERPOSE(my_nw_resolver_create_with_path, nw_resolver_create_with_path);
INTERPOSE(my_nw_resolver_set_update_handler, nw_resolver_set_update_handler);
INTERPOSE(my_nw_resolver_cancel, nw_resolver_cancel);
INTERPOSE(my_nw_array_get_count, nw_array_get_count);
INTERPOSE(my_nw_array_get_object_at_index, nw_array_get_object_at_index);
