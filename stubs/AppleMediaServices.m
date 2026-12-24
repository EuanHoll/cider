// The App Store's catalog, which the Extensions pane asks for pictures of extensions. It needs an Apple device, so
// each request fails with an error, which Safari handles; nil in place of these objects would crash it.
@interface NSObject (AMS)
+ (id)alloc;
- (id)init;
+ (id)errorWithDomain:(NSString *)d code:(long)c userInfo:(id)i;
@end

@interface NSError : NSObject
@end
extern id objc_autorelease(id), objc_retain(id);
extern id _Block_copy(id);
extern void _Block_release(id);
extern void dispatch_async_f(void *, void *, void (*)(void *)), *dispatch_get_global_queue(long, unsigned long);
NSString *const AMSMediaArtworkFormatPNG = @"png", *const AMSMediaArtworkCropStyleIconMask = @"ia";

@interface AMSBag : NSObject
@end

@implementation AMSBag (Compat)

+ (id)bagForProfile:(NSString *)profile profileVersion:(NSString *)version {
    return objc_autorelease([[self alloc] init]);
}

@end

static void fail(void *block) {
    struct {
        void *isa;
        int flags, reserved;
        void (*invoke)(void *, id, id);
    } *b = block;

    b->invoke(b, 0, [NSError errorWithDomain:@"AMSErrorDomain" code:2 userInfo:0]);
    _Block_release((id)b);
}

__attribute__((objc_runtime_name("SOWMediaPromise")))
@interface Promise : NSObject
@end

@implementation Promise

- (void)addFinishBlock:(id)block {
    dispatch_async_f(dispatch_get_global_queue(0, 0), _Block_copy(block), fail);
}

@end

#define PLAIN(c)                                \
    @interface c : NSObject                     \
    @end                                        \
    @implementation c                           \
    +(BOOL)resolveInstanceMethod : (SEL)s {     \
        return gapResolve((Class)self, s, '-'); \
    }
PLAIN(AMSMediaTask)

+ (NSString *)bagSubProfile {
    return @"AMSMediaTask";
}

+ (NSString *)bagSubProfileVersion {
    return @"1";
}

- (id)initWithType:(long)type clientIdentifier:(id)client clientVersion:(id)version bag:(id)bag {
    return [self init];
}

- (id)perform {
    return objc_autorelease([[Promise alloc] init]);
}
@end

PLAIN(AMSMediaResult) @end
PLAIN(AMSMediaArtwork) @end
