// On a Mac, sound that starts asks nearby devices who gets the shared AirPods. WebKit ends Safari when this class is
// missing, so any page with sound did.
#import "media.h"

@interface AVAudioRoutingArbiter : NSObject
@end

@implementation AVAudioRoutingArbiter

+ (instancetype)sharedRoutingArbiter {
    static id one;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ one = [self new]; });
    return one;
}

- (void)beginArbitrationWithCategory:(NSInteger)category
                   completionHandler:(void (^)(BOOL changed, NSError *error))done {
    if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(NO, nil); });
}

- (void)leaveArbitration {
}

@end

// The media keys: WebKit makes a list of the ones a page answers to. There is no such service here, but an empty
// entry in the list ends the GPU process.
GIVE(CFTypeRef, MRMediaRemoteCommandInfoCreate, (CFAllocatorRef a)) {
    return CFDictionaryCreateMutable(a, 0, NULL, NULL);
}
