// The tab bar moves its tabs with springs. Darling found out when a spring is at rest by trying each 240th of a
// second, hundreds of exponentials for each of the hundred springs that a new tab starts, all of them alike: the
// answer is kept. And it could not copy an animation: Safari hands its layers copies, so no tab ever moved.
#import "sow.h"
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>

// More damping than it takes to come to rest without swinging makes a spring slower; Core Animation only allows that
// where it is asked to (allowsOverdamping). Safari's springs have 15 times as much: here they took 10 seconds, on a
// Mac less than half of one. Of a spring that is held to that
static double pull(CASpringAnimation *a) {
    double m = a.mass, k = a.stiffness;
    return a.damping > 2 * sqrt(k * m) ? sqrt(k / m) : 0;
}

static CGFloat (*old_progress)(CASpringAnimation *, SEL, CFTimeInterval);

static CGFloat progress(CASpringAnimation *self, SEL s, CFTimeInterval t) {
    double w = pull(self);
    return w ? 1 + exp(-w * t) * (-1 + (self.initialVelocity - w) * t) : old_progress(self, s, t);
}

static CFTimeInterval rest(double w, double velocity) {
    double t = 0, b = fabs(velocity - w);
    while (t < 60 && (1 + b * t) * exp(-w * t) >= .001)
        t += 1. / 240;
    return t;
}

static CFTimeInterval (*old_settling)(CASpringAnimation *, SEL);

static CFTimeInterval settling(CASpringAnimation *self, SEL s) {
    static struct {
        double mass, stiffness, damping, velocity, answer;
    } known[32];

    static unsigned next;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    double m = self.mass, k = self.stiffness, d = self.damping, v = self.initialVelocity, a = 0;
    [lock lock];
    for (int i = 0; i < 32; i++) {
        if (known[i].answer && known[i].mass == m && known[i].stiffness == k && known[i].damping == d &&
            known[i].velocity == v)
            a = known[i].answer;
    }
    [lock unlock];
    if (!a) {
        double w = pull(self);
        a = w ? rest(w, v) : old_settling(self, s);
        [lock lock];
        typeof(known[0]) x = {m, k, d, v, a};
        known[next++ % 32] = x;
        [lock unlock];
    }
    return a;
}

struct Part {
    SEL get, set;
    char kind;
};

// What there is to set of this class: its getters and setters
static struct Part *partsOf(Class c, int *n) {
    static NSMutableDictionary *known;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        known = [NSMutableDictionary new];
        lock = [NSLock new];
    });
    [lock lock];
    NSMutableData *d = known[(id)c];
    if (!d) {
        d = [NSMutableData data];
        for (NSString *each in
             [@"duration beginTime timeOffset speed repeatCount repeatDuration autoreverses fillMode delegate "
              @"removedOnCompletion timingFunction keyPath additive cumulative valueFunction fromValue toValue byValue "
              @"mass stiffness damping initialVelocity "
               "values path keyTimes timingFunctions calculationMode tensionValues continuityValues biasValues "
               "rotationMode animations type subtype startProgress endProgress" componentsSeparatedByString:@" "]) {
            NSString *big =
                [[each substringToIndex:1].uppercaseString stringByAppendingString:[each substringFromIndex:1]];
            struct Part p = {NSSelectorFromString(each),
                             NSSelectorFromString([NSString stringWithFormat:@"set%@:", big])};
            if (!class_getInstanceMethod(c, p.get)) p.get = NSSelectorFromString([@"is" stringByAppendingString:big]);
            Method g = class_getInstanceMethod(c, p.get);
            if (!g || !class_getInstanceMethod(c, p.set)) continue;
            char t[32] = "";
            method_getReturnType(g, t, 32);
            p.kind = t[0];
            [d appendBytes:&p length:sizeof p];
        }
        known[(id)c] = d;
    }
    [lock unlock];
    *n = (int)(d.length / sizeof(struct Part));
    return (struct Part *)d.bytes;
}

static id copied(CAAnimation *self, SEL s, NSZone *z) {
    Class c = object_getClass(self);
    CAAnimation *a = [[self class] new];
    int n;
    struct Part *p = partsOf(c, &n);
#define COPY(type)                                                \
    {                                                             \
        type v = ((type (*)(id, SEL))objc_msgSend)(self, p->get); \
        ((void (*)(id, SEL, type))objc_msgSend)(a, p->set, v);    \
    }
    for (; n--; p++) {
        switch (p->kind) {
        case 'd': COPY(double) break;
        case 'f': COPY(float) break;
        case 'B':
        case 'c': COPY(BOOL) break;
        case '@':
        case '^': COPY(void *) break;
        }
    }
    return a;
}

__attribute__((constructor)) static void start(void) {
    Method m = class_getInstanceMethod([CASpringAnimation class], @selector(settlingDuration));
    if (m) old_settling = (void *)method_setImplementation(m, (IMP)settling);
    m = class_getInstanceMethod([CASpringAnimation class], sel_registerName("_springProgressAtTime:"));
    if (m) old_progress = (void *)method_setImplementation(m, (IMP)progress);
    m = class_getInstanceMethod([CAAnimation class], @selector(copyWithZone:));
    if (m) method_setImplementation(m, (IMP)copied);
}
