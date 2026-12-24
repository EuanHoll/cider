// CLLocationManager for Safari: Darling asks a daemon that does not run here; Windows knows the place
// (native/src/place.cpp). Safari asks the user, Windows' privacy settings decide too, so to Safari the Mac's own
// permission is always there.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

typedef struct {
    double latitude, longitude;
} Coordinate;

static char queueKey, workKey, lastKey;

static dispatch_queue_t queueOf(id self) {
    return (dispatch_queue_t)objc_getAssociatedObject(self, &queueKey) ?: dispatch_get_main_queue();
}

static int always(id self, SEL s) { return 3; }

static BOOL yes(id self, SEL s) { return YES; }

static void nothing(id self, SEL s) {}

static id with(id self, SEL s, NSString *bundle, id delegate, dispatch_queue_t q) {
    if (!(self = [self init])) return nil;
    if (q) objc_setAssociatedObject(self, &queueKey, (id)q, OBJC_ASSOCIATION_RETAIN);
    [self performSelector:@selector(setDelegate:) withObject:delegate];
    SEL changed = sel_registerName("locationManagerDidChangeAuthorization:");
    dispatch_async(queueOf(self), ^{
        id d = [self performSelector:@selector(delegate)];
        if ([d respondsToSelector:changed]) [d performSelector:changed withObject:self];
    });
    return self;
}

static void stop(id self, SEL s) {
    dispatch_source_t t = (dispatch_source_t)objc_getAssociatedObject(self, &workKey);
    if (t) {
        dispatch_source_cancel(t);
        objc_setAssociatedObject(self, &workKey, nil, OBJC_ASSOCIATION_RETAIN);
    }
}

static void tell(id self, const double *p, int state) {
    id d = [self performSelector:@selector(delegate)];
    SEL failed = sel_registerName("locationManager:didFailWithError:"),
        many = sel_registerName("locationManager:didUpdateLocations:"),
        one = sel_registerName("locationManager:didUpdateToLocation:fromLocation:");
    // denied: 0, "unknown", means "wait"
    if (state != 1) {
        if ([d respondsToSelector:failed]) {
            [d performSelector:failed
                    withObject:self
                    withObject:[NSError errorWithDomain:@"kCLErrorDomain" code:1 userInfo:nil]];
        }
        return;
    }
    Coordinate c = {p[0], p[1]};
    id place = ((id (*)(id, SEL, Coordinate, double, double, double, NSDate *))objc_msgSend)(
        [objc_getClass("CLLocation") alloc],
        sel_registerName("initWithCoordinate:altitude:horizontalAccuracy:verticalAccuracy:timestamp:"), c, 0, p[2], -1,
        [NSDate date]);
    if ([d respondsToSelector:many])
        [d performSelector:many withObject:self withObject:@[ place ]];
    else if ([d respondsToSelector:one])
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(d, one, self, place, objc_getAssociatedObject(self, &lastKey));
    objc_setAssociatedObject(self, &lastKey, place, OBJC_ASSOCIATION_RETAIN);
    [place release];
}

static void start(id self, SEL s) {
    stop(self, s);
    id w = [objc_getClass("NSWorkspace") performSelector:@selector(sharedWorkspace)];
    SEL ask = sel_registerName("_ciderPlace:again:");
    if (![w respondsToSelector:ask]) return tell(self, NULL, 2);
    // Not retained: stop, or dealloc, ends it
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queueOf(self));
    __block int tick = 0;
    __block BOOL told = NO;
    __block id me = self;
    dispatch_source_set_timer(t, DISPATCH_TIME_NOW, 25e7, 1e7);
    dispatch_source_set_event_handler(t, ^{ // looks again each half minute while the page watches
        BOOL again = tick++ % 120 == 0;
        if (again) told = NO;
        if (told) return;
        double p[3];
        int state = ((int (*)(id, SEL, double *, BOOL))objc_msgSend)(w, ask, p, again);
        if (state) {
            told = YES;
            tell(me, p, state);
        }
    });
    objc_setAssociatedObject(self, &workKey, (id)t, OBJC_ASSOCIATION_RETAIN);
    dispatch_resume(t);
    dispatch_release(t);
}

static void (*old_dealloc)(id, SEL);

static void gone(id self, SEL s) {
    stop(self, s);
    old_dealloc(self, s);
}

__attribute__((constructor)) static void SOWInstallLocation(void) {
    Class c = objc_getClass("CLLocationManager"), m = object_getClass((id)c);
    if (!c) return;
    class_replaceMethod(c, sel_registerName("initWithEffectiveBundleIdentifier:delegate:onQueue:"), (IMP)with,
                        "@@:@@@");
    for (int i = 0; i < 2; i++) {
        Class k = i ? m : c;
        class_replaceMethod(k, sel_registerName("authorizationStatus"), (IMP)always, "i@:");
        class_replaceMethod(k, sel_registerName("locationServicesEnabled"), (IMP)yes, "c@:");
    }
    class_replaceMethod(m, sel_registerName("authorizationStatusForBundleIdentifier:"), (IMP)always, "i@:@");
    class_replaceMethod(c, sel_registerName("requestWhenInUseAuthorization"), (IMP)nothing, "v@:");
    class_replaceMethod(c, sel_registerName("requestAlwaysAuthorization"), (IMP)nothing, "v@:");
    class_replaceMethod(c, sel_registerName("startUpdatingLocation"), (IMP)start, "v@:");
    class_replaceMethod(c, sel_registerName("requestLocation"), (IMP)start, "v@:");
    class_replaceMethod(c, sel_registerName("stopUpdatingLocation"), (IMP)stop, "v@:");
    Method d = class_getInstanceMethod(c, sel_registerName("dealloc"));
    old_dealloc = (void *)method_getImplementation(d);
    class_replaceMethod(c, sel_registerName("dealloc"), (IMP)gone, "v@:");
}
