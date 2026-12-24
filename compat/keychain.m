// Safari's keychain: saved passwords, what goes with them, the names and passwords for sites that ask by themselves,
// and the key with which WebKit locks the keys that pages put into their databases (IndexedDB). Darling's keychain
// refuses all of it (errSecMissingEntitlement, errSecCSNoSuchCode: it cannot tell which program asks), so that a
// saved password was forgotten at the end, and a page that needs to keep a key ended (Netflix' player). Here they lie
// in files beside the keychain, which Windows locks for this Windows user (DPAPI). Certificates and keys go to the
// keychain as before.
#include "interpose.h"
#import <Foundation/Foundation.h>
#include <Security/Security.h>
#include <elfcalls.h>
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>
#include "../native/src/window.h"

extern const struct elf_calls *_elfcalls;

static NSData *windows(NSData *d, BOOL lock) {
    static int64_t (*call)(uint32_t, struct win_call *);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *l = &_elfcalls && _elfcalls ? _elfcalls->dlopen("cider-window") : NULL;
        if (l) call = _elfcalls->dlsym(l, "window_call");
    });
    if (!call || !d.length) return nil;
    NSMutableData *o = [NSMutableData dataWithLength:d.length + 4096];
    struct win_lock l = {d.bytes, d.length, o.mutableBytes, o.length};
    struct win_call c = {.a = lock, .p = &l};
    int64_t n = call(WIN_LOCK, &c);
    if (n <= 0) return nil;
    o.length = n;
    return o;
}

static NSString *place(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Keychains/WebCrypto.plist"];
}

static NSString *ours(CFDictionaryRef d) {
    NSString *a = [(NSDictionary *)d objectForKey:(id)kSecAttrAccount];
    return [a isKindOfClass:[NSString class]] && [a hasPrefix:@"com.apple.WebKit.WebCrypto.master+"] ? a : nil;
}

// d: nil takes it away
static OSStatus keep(NSString *a, NSData *d) {
    @synchronized([NSFileManager class]) {
        NSMutableDictionary *all =
            [NSMutableDictionary dictionaryWithContentsOfFile:place()] ?: [NSMutableDictionary dictionary];
        if (!d && !all[a]) return errSecItemNotFound;
        if (d)
            all[a] = d;
        else
            [all removeObjectForKey:a];
        NSData *file = [NSPropertyListSerialization dataWithPropertyList:all
                                                                  format:NSPropertyListBinaryFormat_v1_0
                                                                 options:0
                                                                   error:NULL];
        return [file writeToFile:place() atomically:YES] ? errSecSuccess : errSecIO;
    }
}

// Passwords. The list is locked as a whole, names and all.
static NSString *list(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Keychains/Passwords.cider"];
}

static BOOL mine(id ref) {
    return ([ref isKindOfClass:[NSData class]] && [ref length] == sizeof(CFUUIDBytes)) ||
           ([ref isKindOfClass:[NSArray class]] && [ref count] && mine([ref firstObject]));
}

static BOOL password(NSDictionary *d) {
    id c = d[(id)kSecClass];
    if (!c && mine(d[(id)kSecValuePersistentRef] ?: d[(id)kSecMatchItemList])) return YES;
    return [c isEqual:(id)kSecClassInternetPassword] || [c isEqual:(id)kSecClassGenericPassword];
}

// bad: there is a list and it cannot be read; then it must not be written over
static NSMutableArray *items(BOOL *bad) {
    if (bad) *bad = NO;
    NSData *file = [NSData dataWithContentsOfFile:list()];
    if (!file.length) return [NSMutableArray array];
    NSData *open = windows(file, NO);
    id a = open ? [NSPropertyListSerialization propertyListWithData:open
                                                            options:NSPropertyListMutableContainers
                                                             format:NULL
                                                              error:NULL]
                : nil;
    if ([a isKindOfClass:[NSMutableArray class]]) return a;
    if (bad) *bad = YES;
    return [NSMutableArray array];
}

static OSStatus write_items(NSArray *a) {
    NSData *plain = [NSPropertyListSerialization dataWithPropertyList:a
                                                               format:NSPropertyListBinaryFormat_v1_0
                                                              options:0
                                                                error:NULL],
           *locked = plain ? windows(plain, YES) : nil;
    if (!locked) return errSecParam;
    [[NSFileManager defaultManager] createDirectoryAtPath:list().stringByDeletingLastPathComponent
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    return [locked writeToFile:list() atomically:YES] ? errSecSuccess : errSecIO;
}

// One at a time, over all of Safari's processes
static OSStatus locked(OSStatus (^work)(void)) {
    @synchronized([NSFileManager class]) {
        int f = open([list() stringByAppendingString:@".lock"].fileSystemRepresentation, O_RDWR | O_CREAT, 0600);
        if (f >= 0) flock(f, LOCK_EX);
        OSStatus r = work();
        if (f >= 0) {
            flock(f, LOCK_UN);
            close(f);
        }
        return r;
    }
}

static BOOL attribute(NSString *k) {
    return ![k hasPrefix:@"r_"] && ![k hasPrefix:@"m_"] && ![k hasPrefix:@"u_"] && ![k hasPrefix:@"v_"] &&
           ![k isEqual:(id)kSecUseDataProtectionKeychain] && ![k isEqual:(id)kSecAttrSynchronizable] &&
           ![k isEqual:(id)kSecAttrAccessGroup] && ![k isEqual:(id)kSecAttrAccessControl] &&
           ![k isEqual:(id)kSecAttrAccessible];
}

static BOOL plain(id v) {
    return [v isKindOfClass:[NSString class]] || [v isKindOfClass:[NSNumber class]] ||
           [v isKindOfClass:[NSData class]] || [v isKindOfClass:[NSDate class]];
}

static BOOL empty(id v) {
    return !v || ([v respondsToSelector:@selector(length)] && ![v length]) ||
           ([v isKindOfClass:[NSNumber class]] && ![v doubleValue]);
}

static BOOL fits(NSDictionary *item, NSDictionary *q) {
    if (q[(id)kSecClass] && ![item[(id)kSecClass] isEqual:q[(id)kSecClass]]) return NO;
    id own = item[(id)kSecValuePersistentRef] ?: @"", ref = q[(id)kSecValuePersistentRef];
    if (ref && ![ref isEqual:own] && !([ref isKindOfClass:[NSArray class]] && [ref containsObject:own])) return NO;
    id g = q[(id)kSecAttrAccessGroup], h = item[(id)kSecAttrAccessGroup];
    if (g && h && ![g isEqual:h]) return NO;
    NSArray *some = q[(id)kSecMatchItemList];
    if ([some isKindOfClass:[NSArray class]] && ![some containsObject:item[(id)kSecValuePersistentRef] ?: @""])
        return NO;
    for (NSString *k in q)
        if (attribute(k) && plain(q[k]) && ![q[k] isEqual:item[k]] && !(empty(q[k]) && empty(item[k]))) return NO;
    return YES;
}

// What was asked for: nil when nothing was
static id answer(NSDictionary *item, NSDictionary *q) {
    BOOL data = [q[(id)kSecReturnData] boolValue], all = [q[(id)kSecReturnAttributes] boolValue],
         ref = [q[(id)kSecReturnPersistentRef] boolValue];
    if (!data && !all && !ref) return nil;
    if (data && !all && !ref) return item[(id)kSecValueData] ?: [NSData data];
    if (ref && !all && !data) return item[(id)kSecValuePersistentRef];
    NSMutableDictionary *o =
        all ? [NSMutableDictionary dictionaryWithDictionary:item] : [NSMutableDictionary dictionary];
    [o removeObjectForKey:(id)kSecValueData];
    [o removeObjectForKey:(id)kSecValuePersistentRef];
    if (data && item[(id)kSecValueData]) o[(id)kSecValueData] = item[(id)kSecValueData];
    if (ref) o[(id)kSecValuePersistentRef] = item[(id)kSecValuePersistentRef];
    return o;
}

static void take(NSMutableDictionary *item, NSDictionary *d) {
    for (NSString *k in d) {
        if (([k isEqual:(id)kSecValueData] ||
             (![k hasPrefix:@"r_"] && ![k hasPrefix:@"m_"] && ![k hasPrefix:@"u_"] && ![k hasPrefix:@"v_"])) &&
            plain(d[k]) && ![k isEqual:(id)kSecUseDataProtectionKeychain])
            item[k] = d[k];
        else if (d[k] == [NSNull null])
            [item removeObjectForKey:k];
    }
    item[(id)kSecAttrModificationDate] = [NSDate date];
}

// SOW_KEYCHAIN=1, for tests; never what is secret
static void say(const char *what, CFDictionaryRef d, OSStatus r) {
    static int on = -1;
    if (on < 0) on = getenv("SOW_KEYCHAIN") != NULL;
    if (!on) return;
    NSMutableDictionary *o = [NSMutableDictionary dictionaryWithDictionary:(NSDictionary *)d];
    if (o[(id)kSecValueData]) o[(id)kSecValueData] = @"…";
    fprintf(stderr, "[keychain] %s %d %s\n", what, (int)r,
            [[o description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "].UTF8String);
}

static NSString *const same[] = {@"acct", @"sdmn", @"srvr", @"ptcl", @"atyp", @"port", @"path", @"svce"};

static OSStatus add_(CFDictionaryRef c, CFTypeRef *r) {
    NSDictionary *d = (NSDictionary *)c;
    if (!password(d)) return SecItemAdd(c, r);
    return locked(^OSStatus {
        BOOL bad;
        NSMutableArray *a = items(&bad);
        if (bad) return errSecNotAvailable;
        for (NSDictionary *i in a) {
            BOOL is = [i[(id)kSecClass] isEqual:d[(id)kSecClass]] &&
                      [(i[(id)kSecAttrAccessGroup] ?: @"") isEqual:d[(id)kSecAttrAccessGroup] ?: @""];
            for (unsigned n = 0; is && n < sizeof same / sizeof *same; n++) {
                id x = i[same[n]], y = d[same[n]];
                is = [x isEqual:y] || (empty(x) && empty(y));
            }
            if (is) return errSecDuplicateItem;
        }
        NSMutableDictionary *i = [NSMutableDictionary dictionary];
        take(i, d);
        if (!i[(id)kSecAttrCreationDate]) i[(id)kSecAttrCreationDate] = [NSDate date];
        CFUUIDRef u = CFUUIDCreate(NULL);
        CFUUIDBytes b = CFUUIDGetUUIDBytes(u);
        CFRelease(u);
        i[(id)kSecValuePersistentRef] = [NSData dataWithBytes:&b length:sizeof b];
        [a addObject:i];
        OSStatus e = write_items(a);
        id o = e ? nil : answer(i, d);
        if (r) *r = o ? CFRetain((CFTypeRef)o) : NULL;
        return e;
    });
}

static OSStatus find_(CFDictionaryRef c, CFTypeRef *r) {
    NSDictionary *q = (NSDictionary *)c;
    if (!password(q)) return SecItemCopyMatching(c, r);
    __block NSArray *a = nil;
    locked(^OSStatus {
        a = [items(NULL) retain];
        return 0;
    });
    [a autorelease];
    id limit = q[(id)kSecMatchLimit];
    BOOL all =
        [limit isEqual:(id)kSecMatchLimitAll] || ([limit isKindOfClass:[NSNumber class]] && [limit integerValue] > 1);
    NSMutableArray *o = [NSMutableArray array];
    BOOL any = NO;
    for (NSDictionary *i in a) {
        if (fits(i, q)) {
            any = YES;
            id x = answer(i, q);
            if (x) [o addObject:x];
            if (!all) break;
        }
    }
    if (!any) {
        if (r) *r = NULL;
        return errSecItemNotFound;
    }
    if (r) *r = !o.count ? NULL : CFRetain((CFTypeRef)(all ? o : o[0]));
    return errSecSuccess;
}

static OSStatus change_(CFDictionaryRef c, CFDictionaryRef to) {
    NSDictionary *q = (NSDictionary *)c;
    if (!password(q)) return SecItemUpdate(c, to);
    return locked(^OSStatus {
        BOOL bad, any = NO;
        NSMutableArray *a = items(&bad);
        if (bad) return errSecNotAvailable;
        for (NSMutableDictionary *i in a) {
            if (fits(i, q)) {
                any = YES;
                take(i, (NSDictionary *)to);
            }
        }
        return any ? write_items(a) : errSecItemNotFound;
    });
}

static OSStatus drop_(CFDictionaryRef c) {
    NSDictionary *q = (NSDictionary *)c;
    if (!password(q)) return SecItemDelete(c);
    return locked(^OSStatus {
        BOOL bad;
        NSMutableArray *a = items(&bad), *out = [NSMutableArray array];
        if (bad) return errSecNotAvailable;
        for (NSDictionary *i in a)
            if (fits(i, q)) [out addObject:i];
        if (!out.count) return errSecItemNotFound;
        [a removeObjectsInArray:out];
        return write_items(a);
    });
}

static OSStatus add(CFDictionaryRef d, CFTypeRef *r) {
    NSString *a = ours(d);
    NSData *v = a ? [(NSDictionary *)d objectForKey:(id)kSecValueData] : nil,
           *shut = [v isKindOfClass:[NSData class]] ? windows(v, YES) : nil;
    if (!shut) {
        OSStatus e = add_(d, r);
        say("add", d, e);
        return e;
    }
    if (r) *r = NULL;
    return keep(a, shut);
}

static OSStatus find(CFDictionaryRef d, CFTypeRef *r) {
    NSString *a = ours(d);
    NSData *shut = a ? [[NSDictionary dictionaryWithContentsOfFile:place()] objectForKey:a] : nil,
           *v = [shut isKindOfClass:[NSData class]] ? windows(shut, NO) : nil;
    if (!v) {
        OSStatus e = find_(d, r);
        say("find", d, e);
        return e;
    }
    if (r) *r = [[(NSDictionary *)d objectForKey:(id)kSecReturnData] boolValue] ? CFRetain((CFTypeRef)v) : NULL;
    return errSecSuccess;
}

static OSStatus drop(CFDictionaryRef d) {
    NSString *a = ours(d);
    if (a && !keep(a, nil)) return errSecSuccess;
    OSStatus e = drop_(d);
    say("delete", d, e);
    return e;
}

static OSStatus change(CFDictionaryRef d, CFDictionaryRef to) {
    OSStatus e = change_(d, to);
    say("change", d, e);
    return e;
}

INTERPOSE(add, SecItemAdd);
INTERPOSE(find, SecItemCopyMatching);
INTERPOSE(drop, SecItemDelete);
INTERPOSE(change, SecItemUpdate);
