// Sending an NSFileHandle to another process, which Darling's Foundation leaves undone (it traps).
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <xpc/xpc.h>

@interface NSCoder (SOWXPC)
- (void)encodeXPCObject:(xpc_object_t)o forKey:(NSString *)key;
- (xpc_object_t)decodeXPCObjectOfType:(xpc_type_t)type forKey:(NSString *)key;
@end

static void encode(NSFileHandle *self, SEL s, NSCoder *coder) {
    if (![coder isKindOfClass:objc_getClass("NSXPCCoder")]) [NSException raise:NSInvalidArgumentException format:@"File handles can only be encoded by xpc coders"];
    xpc_object_t fd = xpc_fd_create(self.fileDescriptor);
    if (fd) { [coder encodeXPCObject:fd forKey:@"fd"]; xpc_release(fd); }
}
static id decode(NSFileHandle *self, SEL s, NSCoder *coder) {
    [self release];
    if (![coder isKindOfClass:objc_getClass("NSXPCCoder")]) [NSException raise:NSInvalidArgumentException format:@"File handles can only be decoded by xpc coders"];
    xpc_object_t o = [coder decodeXPCObjectOfType:XPC_TYPE_FD forKey:@"fd"]; int fd = o ? xpc_fd_dup(o) : -1;
    return fd < 0 ? nil : [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
}
__attribute__((constructor)) static void install(void) {
    method_setImplementation(class_getInstanceMethod(objc_getClass("NSConcreteFileHandle"), @selector(encodeWithCoder:)), (IMP)encode);
    method_setImplementation(class_getInstanceMethod([NSFileHandle class], @selector(initWithCoder:)), (IMP)decode);
}
