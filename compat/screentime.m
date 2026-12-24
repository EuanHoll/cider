// Screen Time, switched off: no history is kept and no site is blocked.
#import "sow.h"

@interface STWebHistory : NSObject
@end

@implementation STWebHistory

- (id)initWithBundleIdentifier:(NSString *)b error:(NSError **)e {
    return [self init];
}

- (id)initWithBundleIdentifier:(NSString *)b profileIdentifier:(NSString *)p error:(NSError **)e {
    return [self init];
}

- (id)initWithProfileIdentifier:(NSString *)p {
    return [self init];
}

- (void)fetchAllHistoryWithCompletionHandler:(void (^)(NSSet *, NSError *))done {
    done([NSSet set], nil);
}

- (void)fetchHistoryDuringInterval:(id)i completionHandler:(void (^)(NSSet *, NSError *))done {
    done([NSSet set], nil);
}

- (void)deleteHistoryForURL:(NSURL *)u {
}

- (void)deleteHistoryDuringInterval:(id)i {
}

- (void)deleteAllHistory {
}

@end

@interface STWebpageController : NSViewController
@property (copy) NSURL *URL;
@property (copy) NSString *profileIdentifier;
@property BOOL suppressUsageRecording, URLIsPlayingVideo, URLIsPictureInPicture;
@property (readonly) BOOL URLIsBlocked;
@end

@implementation STWebpageController
@synthesize URL, profileIdentifier, suppressUsageRecording, URLIsPlayingVideo, URLIsPictureInPicture;

- (BOOL)URLIsBlocked {
    return NO;
}

- (BOOL)setBundleIdentifier:(NSString *)b error:(NSError **)e {
    return YES;
}

- (void)loadView {
    self.view = [[NSView new] autorelease];
    self.view.hidden = YES;
}

@end

@interface STScreenTimeConfiguration : NSObject
@end

@implementation STScreenTimeConfiguration

- (BOOL)enforcesChildRestrictions {
    return NO;
}

@end

@interface STScreenTimeConfigurationObserver : NSObject
@end

@implementation STScreenTimeConfigurationObserver {
    STScreenTimeConfiguration *configuration;
}

- (id)initWithUpdateQueue:(dispatch_queue_t)q {
    if ((self = [super init])) configuration = [STScreenTimeConfiguration new];
    return self;
}

- (id)configuration {
    return configuration;
}

- (void)startObserving {
}

- (void)stopObserving {
}

- (void)dealloc {
    [configuration release];
    [super dealloc];
}

@end
