// Darling's NSXPCInterface only knows the methods a protocol declares itself, not those of the protocols it adopts.
#include "interpose.h"
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import "sow.h"

static void addMethods(NSMutableDictionary *methods, Protocol *p) {
    unsigned n = 0;
    Protocol **adopted = protocol_copyProtocolList(p, &n);
    for (unsigned i = 0; i < n; i++) {
        for (int required = 0; required < 2; required++) {
            unsigned count = 0;
            struct objc_method_description *m = protocol_copyMethodDescriptionList(adopted[i], required, YES, &count);
            for (unsigned j = 0; j < count; j++) {
                NSString *name = NSStringFromSelector(m[j].name);
                if (methods[name]) continue;
                id info = [[objc_getClass("_NSXPCInterfaceMethodInfo") alloc]
                    performSelector:sel_registerName("initWithProtocol:selector:")
                         withObject:adopted[i]
                         withObject:(id)m[j].name];
                if (info) methods[name] = info;
                [info release];
            }
            free(m);
        }
        addMethods(methods, adopted[i]);
    }
    free(adopted);
}

static void (*old_populate)(id, SEL);

static void populate(id self, SEL _cmd) {
    old_populate(self, _cmd);
    addMethods(object_getIvar(self, class_getInstanceVariable([self class], "_methods")),
               [(NSXPCInterface *)self protocol]);
}

// A service asks which entitlements its caller has; Darling has no answer. They are in the signature of the caller's
// program.
#import <xpc/xpc.h>
#import <mach-o/fat.h>
#import <mach-o/loader.h>
#import <libkern/OSByteOrder.h>
extern int proc_pidpath(int pid, void *buffer, uint32_t size);
extern xpc_object_t _CFXPCCreateXPCObjectFromCFObject(CFTypeRef),
    xpc_connection_copy_entitlement_value(xpc_connection_t, const char *);

static uint32_t big(const uint8_t *p) { return OSReadBigInt32(p, 0); }

static NSDictionary *entitlementsOf(NSString *program) {
    NSData *file = [NSData dataWithContentsOfFile:program options:NSDataReadingMappedAlways error:NULL];
    const uint8_t *p = file.bytes, *end = p + file.length;
#define NEED(from, size) \
    if ((from) < (const uint8_t *)file.bytes || (size_t)(end - (from)) < (size_t)(size) || (from) > end) return nil
    NEED(p, 4096);
    if (big(p) == FAT_MAGIC) {
        const struct fat_arch *a = (void *)(p + sizeof(struct fat_header));
        int n = big(p + 4), i = 0;
        while (i < n && i < 16 && OSSwapBigToHostInt32(a[i].cputype) != CPU_TYPE_X86_64)
            i++;
        if (i == n || i == 16) return nil;
        p += OSSwapBigToHostInt32(a[i].offset);
        NEED(p, sizeof(struct mach_header_64));
    }
    const struct mach_header_64 *h = (void *)p;
    if (h->magic != MH_MAGIC_64) return nil;
    NEED(p, sizeof *h + h->sizeofcmds);
    const uint8_t *c = p + sizeof *h, *commandsEnd = c + h->sizeofcmds;
    for (uint32_t i = 0; i < h->ncmds && commandsEnd - c >= (long)sizeof(struct linkedit_data_command);
         i++, c += ((struct load_command *)c)->cmdsize) {
        const struct linkedit_data_command *l = (void *)c;
        if (l->cmd != LC_CODE_SIGNATURE) continue;
        const uint8_t *signature = p + l->dataoff;
        NEED(signature, 12);
        uint32_t parts = big(signature + 8);
        NEED(signature, 12 + 8ull * parts);
        for (uint32_t j = 0; j < parts; j++) {
            const uint8_t *part = signature + big(signature + 16 + 8 * j);
            NEED(part, 8);
            if (big(part) != 0xfade7171 || big(part + 4) < 8) continue; // the entitlements as a property list
            NEED(part, big(part + 4));
            return [NSPropertyListSerialization propertyListWithData:[NSData dataWithBytes:part + 8
                                                                                    length:big(part + 4) - 8]
                                                             options:0
                                                              format:NULL
                                                               error:NULL];
        }
    }
    return nil;
}

static id entitlement(int pid, NSString *name) {
    char path[4096];
    int n = name ? proc_pidpath(pid, path, sizeof path) : 0;
    if (n <= 0) return nil;
    return entitlementsOf([[NSFileManager defaultManager] stringWithFileSystemRepresentation:path length:n])[name];
}

static id valueForEntitlement(NSXPCConnection *self, SEL s, NSString *name) {
    return entitlement(self.processIdentifier, name);
}

static xpc_object_t copyEntitlement(xpc_connection_t c, const char *name) {
    @autoreleasepool {
        id value = name ? entitlement(xpc_connection_get_pid(c), @(name)) : nil;
        return value ? _CFXPCCreateXPCObjectFromCFObject(value) : NULL;
    }
}

INTERPOSE(copyEntitlement, xpc_connection_copy_entitlement_value);

__attribute__((constructor)) static void SOWInstallXPC(void) {
    Method m = class_getInstanceMethod([NSXPCInterface class], sel_registerName("_populateMethodInfo"));
    if (m) old_populate = (void *)method_setImplementation(m, (IMP)populate);
    class_replaceMethod([NSXPCConnection class], sel_registerName("valueForEntitlement:"), (IMP)valueForEntitlement,
                        "@@:@");
}
