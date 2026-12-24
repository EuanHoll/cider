// Sending an NSFileHandle to another process, which Darling's Foundation leaves undone (it traps).
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <objc/message.h>
#include <mach/mach.h>
#include <xpc/xpc.h>

@interface NSCoder (SOWXPC)
- (void)encodeXPCObject:(xpc_object_t)o forKey:(NSString *)key;
- (xpc_object_t)decodeXPCObjectOfType:(xpc_type_t)type forKey:(NSString *)key;
@end

static void encode(NSFileHandle *self, SEL s, NSCoder *coder) {
    if (![coder isKindOfClass:objc_getClass("NSXPCCoder")])
        [NSException raise:NSInvalidArgumentException format:@"File handles can only be encoded by xpc coders"];
    xpc_object_t fd = xpc_fd_create(self.fileDescriptor);
    if (fd) {
        [coder encodeXPCObject:fd forKey:@"fd"];
        xpc_release(fd);
    }
}

static id decode(NSFileHandle *self, SEL s, NSCoder *coder) {
    [self release];
    if (![coder isKindOfClass:objc_getClass("NSXPCCoder")])
        [NSException raise:NSInvalidArgumentException format:@"File handles can only be decoded by xpc coders"];
    xpc_object_t o = [coder decodeXPCObjectOfType:XPC_TYPE_FD forKey:@"fd"];
    int fd = o ? xpc_fd_dup(o) : -1;
    return fd < 0 ? nil : [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
}

// Darling's coders never let go of the objects that travel beside a message. A pipe in there stayed open for ever,
// and its reader waited for the end: Safari's search in the history for a typed address, before it goes there.
static void dealloc(NSCoder *self, SEL s) {
    void *objects = NULL;
    object_getInstanceVariable(self, "_oolObjects", &objects);
    if (objects) xpc_release((xpc_object_t)objects);
    struct objc_super up = {self, objc_getClass("NSXPCCoder")};
    ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&up, s);
}

// ...and libxpc keeps the port of a received descriptor twice: the message's own right and one more.
extern mach_port_t _xpc_fd_get_port(xpc_object_t fd);
static id (*receive)(Class, SEL, id);

static id receive_once(Class self, SEL s, id reader) {
    id fd = receive(self, s, reader);
    if (fd) mach_port_deallocate(mach_task_self(), _xpc_fd_get_port((xpc_object_t)fd));
    return fd;
}

__attribute__((constructor)) static void install(void) {
    Method m = class_getClassMethod(objc_getClass("OS_xpc_fd"), @selector(deserialize:));
    if (m) receive = (void *)method_setImplementation(m, (IMP)receive_once);
    for (NSString *name in @[ @"NSXPCEncoder", @"NSXPCDecoder" ])
        class_addMethod(NSClassFromString(name), @selector(dealloc), (IMP)dealloc, "v@:");
    method_setImplementation(
        class_getInstanceMethod(objc_getClass("NSConcreteFileHandle"), @selector(encodeWithCoder:)), (IMP)encode);
    method_setImplementation(class_getInstanceMethod([NSFileHandle class], @selector(initWithCoder:)), (IMP)decode);
}
