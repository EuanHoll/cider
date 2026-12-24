// Damaged MP4 files must never harm the GPU process. Runs in Darling (fuzz_mp4.sh): changes bytes of real films and
// reads their boxes from memory that ends at a forbidden page, so that reading one byte too far is a crash. Every
// tenth goes through the whole stream parser.
#import "../../media/mp4.h"
#import <AVFoundation/AVFoundation.h>
#include <dlfcn.h>
#include <signal.h>
#include <sys/mman.h>
#include <unistd.h>
static int turn, seed, samples, movies, streams;
static char *step = "";

static void crashed(int s) {
    char t[200];
    int n = snprintf(t, sizeof t, "CRASH signal %d: seed %d, turn %d, %s\n", s, seed, turn, step);
    write(1, t, n);
    _exit(1);
}

static uint32_t dice(void) {
    static uint64_t x;
    if (!x) x = 88172645463325252ull ^ (uint64_t)seed * 0x9e3779b97f4a7c15ull;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    return (uint32_t)(x >> 16);
}

@interface Output : NSObject
@end

@implementation Output

- (void)streamDataParser:(id)p didParseStreamDataAsAsset:(id)a {
}

- (void)streamDataParser:(id)p didParseStreamDataAsAsset:(id)a withDiscontinuity:(BOOL)d {
}

- (void)streamDataParser:(id)p didFailToParseStreamDataWithError:(NSError *)e {
}

- (void)streamDataParser:(id)p
     didProvideMediaData:(CMSampleBufferRef)b
              forTrackID:(int)t
               mediaType:(NSString *)m
                   flags:(NSUInteger)f {
    streams++;
}

- (void)streamDataParser:(id)p didReachEndOfTrackWithTrackID:(int)t mediaType:(NSString *)m {
}

@end

// Fields that lengths and counts are made of get extreme values more often than chance would give.
static void damage(uint8_t *p, size_t n) {
    static const uint32_t odd[] = {0, 1, 7, 8, 0x7fffffff, 0x80000000, 0xffffffff, 0xfffffff0, 0x10000, 0x01000000};
    for (int k = 1 + dice() % 6; k--;) {
        size_t at = dice() % n;
        if (dice() % 2 && at + 4 <= n) {
            uint32_t v = CFSwapInt32(odd[dice() % 10]);
            memcpy(p + (at & ~3), &v, 4);
        } else {
            p[at] = dice();
        }
    }
}

int main(int c, char **v) {
    seed = atoi(v[1]);
    double until = CFAbsoluteTimeGetCurrent() + atof(v[2]);
    signal(SIGSEGV, crashed);
    signal(SIGBUS, crashed);
    signal(SIGABRT, crashed);
    signal(SIGILL, crashed);
    signal(SIGTRAP, crashed);
    void *l = dlopen("/usr/local/lib/libsafari_media.dylib", RTLD_NOW);
    if (!l) {
        printf("%s\n", dlerror());
        return 1;
    }
    typeof(SOWReadMovie) *movie = dlsym(l, "SOWReadMovie");
    typeof(SOWReadFragment) *fragment = dlsym(l, "SOWReadFragment");
    typeof(SOWFindBox) *find = dlsym(l, "SOWFindBox");
    typeof(SOWNextBox) *next = dlsym(l, "SOWNextBox");
    if (!movie || !fragment) return 1;
    const void *(*symbol)(const char *) = dlsym(l, "SOWMediaSymbol");
    Class stream = (Class)symbol("OBJC_CLASS_$_AVStreamDataParser") ?: NSClassFromString(@"AVStreamDataParser");
    Output *out = [Output new];
    size_t page = getpagesize(), room = 64 * page;
    uint8_t *m = mmap(NULL, room + page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    mprotect(m + room, page, PROT_NONE);
    SOWPending *list = NULL;
    size_t space = 0;
    NSMutableArray *moovs = [NSMutableArray array], *moofs = [NSMutableArray array], *heads = [NSMutableArray array];
    for (int i = 3; i < c; i++) {
        NSData *d = [NSData dataWithContentsOfFile:@(v[i])];
        SOWBox all = {d.bytes, (uint8_t *)d.bytes + d.length}, b;
        uint32_t type;
        NSData *moov = nil, *moof = nil;
        while (next(&all, &b, &type)) {
            if (type == 'moov' && !moov)
                moov = [NSData dataWithBytes:b.p length:b.end - b.p];
            else if (type == 'moof' && !moof)
                moof = [NSData dataWithBytes:b.p length:b.end - b.p];
        }
        if (moov && moov.length < room) {
            [moovs addObject:moov];
            [moofs addObject:moof ?: [NSData data]];
            if (moof) [heads addObject:[d subdataWithRange:NSMakeRange(0, MIN(d.length, 200000))]];
        }
    }
    if (!moovs.count || !heads.count) {
        printf("no films to damage\n");
        return 1;
    }
    for (; CFAbsoluteTimeGetCurrent() < until; turn++) {
        @autoreleasepool {
            int k = dice() % moovs.count;
            NSData *d = moovs[k];
            uint8_t *p = m + room - d.length;
            memcpy(p, d.bytes, d.length);
            if (turn % 3) damage(p, d.length);
            step = "moov";
            SOWMovie *film = movie((SOWBox){p, m + room});
            movies += film != nil;
            for (SOWMovieTrack *t in film ? film->tracks : nil)
                samples += t->count;
            d = moofs[k];
            if (film && d.length) {
                p = m + room - d.length;
                memcpy(p, d.bytes, d.length);
                damage(p, d.length);
                step = "moof";
                samples += fragment(film, (SOWBox){p, m + room}, dice(), &list, &space);
            }
            if (turn % 10) continue;
            step = "stream";
            d = heads[dice() % heads.count];
            NSMutableData *whole = [d mutableCopy];
            damage(whole.mutableBytes, dice() % 2 ? 3000 : whole.length);
            id s = [[stream alloc] init];
            [s setDelegate:out];
            for (size_t at = 0; at < whole.length;) {
                size_t n = 1 + dice() % 60000;
                n = MIN(n, whole.length - at);
                [s appendStreamData:[whole subdataWithRange:NSMakeRange(at, n)]];
                at += n;
            }
            [s release];
            [whole release];
        }
    }
    printf("ok seed %d: %d damaged films, %d still had tracks, %d samples listed, %d given by the stream parser\n",
           seed, turn, movies, samples, streams);
    fflush(stdout);
    _exit(0);
}
