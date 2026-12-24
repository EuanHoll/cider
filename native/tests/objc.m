// Objective-C runtime, CoreFoundation and Foundation: classes, exceptions, strings, collections, run loops,
// operations, files.
#import <Foundation/Foundation.h>
#include <objc/runtime.h>
static int bad;
#define CHECK(x)                                        \
    do {                                                \
        if (!(x)) {                                     \
            bad++;                                      \
            printf("FAIL line %d: %s\n", __LINE__, #x); \
        }                                               \
    } while (0)

@protocol Speaks
- (NSString *)speak;
@end

@interface Animal : NSObject <Speaks> {
    int legs;
}
@property (assign) int legs;
@end

@implementation Animal
@synthesize legs;

- (NSString *)speak {
    return [NSString stringWithFormat:@"%d legs", legs];
}

@end

@interface Dog : Animal
@end

@implementation Dog

- (NSString *)speak {
    return [[super speak] stringByAppendingString:@", woof"];
}

@end

@interface Watcher : NSObject {
@public
    int seen;
}
@end

@implementation Watcher

- (void)observeValueForKeyPath:(NSString *)k ofObject:(id)o change:(NSDictionary *)c context:(void *)x {
    seen = [[c objectForKey:NSKeyValueChangeNewKey] intValue];
}

@end

int main(int argc, char **argv) {
    setvbuf(stdout, 0, _IONBF, 0);
    printf("main\n");
    NSAutoreleasePool *pool = [NSAutoreleasePool new];
    Dog *d = [Dog new];
    d.legs = 4;
    CHECK([[d speak] isEqualToString:@"4 legs, woof"]);
    CHECK([d conformsToProtocol:@protocol(Speaks)] && class_getInstanceSize([Dog class]) >= 12);
    id weak = nil;
    objc_storeWeak(&weak, d);
    CHECK(objc_loadWeak(&weak) == d);
    printf("classes ok\n");
    int caught = 0;
    @try {
        [[NSArray array] objectAtIndex:3];
    } @catch (NSException *e) {
        caught = [[e name] isEqualToString:NSRangeException];
    } @finally {
        caught += 2;
    }
    CHECK(caught == 3);
    @try {
        [d performSelector:@selector(nothingLikeThis)];
    } @catch (NSException *e) {
        caught = 9;
    }
    CHECK(caught == 9);
    printf("exceptions ok\n");
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    for (int i = 0; i < 1000; i++)
        [m setObject:[NSNumber numberWithInt:i * i] forKey:[NSString stringWithFormat:@"k%d", i]];
    CHECK([[m objectForKey:@"k31"] intValue] == 961 && [m count] == 1000);
    CHECK([[@"b,a,c" componentsSeparatedByString:@","] sortedArrayUsingSelector:@selector(compare:)].count == 3);
    CHECK([[@"Grüße 世界" uppercaseString] isEqualToString:@"GRÜSSE 世界"]);
    printf("collections ok\n");
    NSData *p = [NSPropertyListSerialization dataWithPropertyList:m
                                                           format:NSPropertyListBinaryFormat_v1_0
                                                          options:0
                                                            error:0];
    CHECK([[NSPropertyListSerialization propertyListWithData:p options:0 format:0 error:0] isEqual:m]);
    id json = [NSJSONSerialization JSONObjectWithData:[@"{\"a\":[1,2.5,true,null]}" dataUsingEncoding:4]
                                              options:0
                                                error:0];
    CHECK([[json objectForKey:@"a"] count] == 4);
    NSDateFormatter *f = [[NSDateFormatter new] autorelease];
    [f setDateFormat:@"yyyy-MM-dd HH:mm"];
    [f setTimeZone:[NSTimeZone timeZoneForSecondsFromGMT:0]];
    CHECK([[f stringFromDate:[NSDate dateWithTimeIntervalSince1970:86400]] isEqualToString:@"1970-01-02 00:00"]);
    printf("formats ok\n");
    Watcher *w = [Watcher new];
    [d addObserver:w forKeyPath:@"legs" options:NSKeyValueObservingOptionNew context:0];
    d.legs = 3;
    CHECK(w->seen == 3);
    [d removeObserver:w forKeyPath:@"legs"];
    __block int ticks = 0;
    CFRunLoopTimerRef t =
        CFRunLoopTimerCreateWithHandler(0, CFAbsoluteTimeGetCurrent() + 0.01, 0.01, 0, 0, ^(CFRunLoopTimerRef r) {
            if (++ticks == 5) CFRunLoopStop(CFRunLoopGetCurrent());
        });
    CFRunLoopAddTimer(CFRunLoopGetCurrent(), t, kCFRunLoopDefaultMode);
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5, false);
    CHECK(ticks == 5);
    CFRunLoopTimerInvalidate(t);
    __block int onMain = 0;
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            onMain = [NSThread isMainThread];
            CFRunLoopStop(CFRunLoopGetMain());
        });
    });
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5, false);
    CHECK(onMain);
    printf("run loop ok\n");
    NSOperationQueue *q = [[NSOperationQueue new] autorelease];
    __block int32_t ran = 0;
    for (int i = 0; i < 100; i++)
        [q addOperationWithBlock:^{ __sync_fetch_and_add(&ran, 1); }];
    [q waitUntilAllOperationsAreFinished];
    CHECK(ran == 100);
    printf("operations ok\n");
    NSString *path =
        [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSProcessInfo processInfo] globallyUniqueString]];
    CHECK([@"text" writeToFile:path atomically:YES encoding:4 error:0]);
    CHECK([[NSString stringWithContentsOfFile:path encoding:4 error:0] isEqual:@"text"]);
    CHECK([[NSFileManager defaultManager] removeItemAtPath:path error:0]);
    CHECK(![[NSFileManager defaultManager] fileExistsAtPath:path]);
    printf("files ok\n");
    [pool drain];
    printf(bad ? "objc: %d failed\n" : "objc: ok\n", bad);
    return bad != 0;
}
