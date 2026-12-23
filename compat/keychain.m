// The key with which WebKit locks the keys that pages put into their databases (IndexedDB). It lies in the Mac's keychain, and Darling's refuses to take it: it cannot tell
// which program asks (errSecCSNoSuchCode). Then no page could keep a key, and those that need to end (Netflix' player). Here Windows locks it for this Windows user
// (DPAPI), and what is locked lies in a file beside the keychain. Everything else goes to the keychain as before.
#import <Foundation/Foundation.h>
#include <Security/Security.h>
#include <elfcalls.h>
#include "../native/src/window.h"

extern const struct elf_calls *_elfcalls;
static NSData *windows(NSData *d, BOOL lock) {
    static int64_t (*call)(uint32_t, struct win_call *); static dispatch_once_t once; dispatch_once(&once, ^{ void *l = &_elfcalls && _elfcalls ? _elfcalls->dlopen("cider-window") : NULL; if (l) call = _elfcalls->dlsym(l, "window_call"); });
    if (!call || !d.length) return nil; NSMutableData *o = [NSMutableData dataWithLength:d.length + 4096]; struct win_lock l = { d.bytes, d.length, o.mutableBytes, o.length }; struct win_call c = { .a = lock, .p = &l }; int64_t n = call(WIN_LOCK, &c); if (n <= 0) return nil; o.length = n; return o;
}
static NSString *place(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Keychains/WebCrypto.plist"]; }
static NSString *ours(CFDictionaryRef d) { NSString *a = [(NSDictionary *)d objectForKey:(id)kSecAttrAccount]; return [a isKindOfClass:[NSString class]] && [a hasPrefix:@"com.apple.WebKit.WebCrypto.master+"] ? a : nil; }
static OSStatus keep(NSString *a, NSData *d) {                                              // d: nil takes it away
    @synchronized ([NSFileManager class]) {
        NSMutableDictionary *all = [NSMutableDictionary dictionaryWithContentsOfFile:place()] ?: [NSMutableDictionary dictionary]; if (!d && !all[a]) return errSecItemNotFound; if (d) all[a] = d; else [all removeObjectForKey:a];
        NSData *file = [NSPropertyListSerialization dataWithPropertyList:all format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL]; return [file writeToFile:place() atomically:YES] ? errSecSuccess : errSecIO;
    }
}
static OSStatus add(CFDictionaryRef d, CFTypeRef *r) {
    NSString *a = ours(d); NSData *v = a ? [(NSDictionary *)d objectForKey:(id)kSecValueData] : nil, *locked = [v isKindOfClass:[NSData class]] ? windows(v, YES) : nil; if (!locked) return SecItemAdd(d, r); if (r) *r = NULL; return keep(a, locked);
}
static OSStatus find(CFDictionaryRef d, CFTypeRef *r) {
    NSString *a = ours(d); NSData *locked = a ? [[NSDictionary dictionaryWithContentsOfFile:place()] objectForKey:a] : nil, *v = [locked isKindOfClass:[NSData class]] ? windows(locked, NO) : nil;
    if (!v) return SecItemCopyMatching(d, r); if (r) *r = [[(NSDictionary *)d objectForKey:(id)kSecReturnData] boolValue] ? CFRetain((CFTypeRef)v) : NULL; return errSecSuccess;
}
static OSStatus drop(CFDictionaryRef d) { NSString *a = ours(d); return a && !keep(a, nil) ? errSecSuccess : SecItemDelete(d); }
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *n, *o; } iItems[] = { { (void *)add, (void *)SecItemAdd }, { (void *)find, (void *)SecItemCopyMatching }, { (void *)drop, (void *)SecItemDelete } };
