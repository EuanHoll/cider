// HTTP Live Streaming (RFC 8216) for <video src="….m3u8">: playlists, segments as MPEG-TS, fragmented MP4 or plain
// AAC, recorded or live, with sound in the same files or in a playlist of its own. All of it becomes samples in one
// table per track, in 1/90000 second from the start of the first list, so the player (films.m) need not know. Not
// here: subtitles, low-latency parts, and streams with DRM, which are refused.
#import "hlsparts.h"
#import <AVFoundation/AVFoundation.h>
#include <CommonCrypto/CommonCryptor.h>

#define AHEAD 30  // seconds that are loaded before they are needed
#define BEHIND 20 // and kept after

static double wall(void) { return CFAbsoluteTimeGetCurrent(); }

@interface SOWChunk : NSObject {
@public
    uint64_t from;
    NSData *data;
    double end;
}
@end

@implementation SOWChunk

- (void)dealloc {
    [data release];
    [super dealloc];
}

@end

@interface SOWStream ()
- (BOOL)add:(NSData *)d of:(SOWSegment *)s to:(SOWLane *)lane;
- (void)pump;
@end

@implementation SOWStream

- (id)initWithFile:(SOWFile *)f text:(NSData *)d {
    if (!(self = [super init])) return nil;
    file = [f retain];
    chunks = [NSMutableArray new];
    offsets = [NSMutableDictionary new];
    keys = [NSMutableDictionary new];
    variant = -1;
    at = NAN;
    NSArray *lines = linesOf(d);
    NSURL *base = f->final ?: f->url;
    BOOL master = NO;
    for (NSString *l in lines)
        master |= [l hasPrefix:@"#EXT-X-STREAM-INF:"];
    if (!master) {
        SOWLane *l = lanes[0] = [SOWLane new];
        l->url = [base retain]; [self list:lines of:base for:l];
        return self;
    }
    NSMutableArray *found = [NSMutableArray array];
    NSMutableDictionary *sound = [NSMutableDictionary dictionary];
    NSDictionary *next = nil;
    NSString *v;
    for (NSString *l in lines) {
        if ((v = after(l, @"#EXT-X-STREAM-INF:"))) {
            next = attributes(v);
        } else if ((v = after(l, @"#EXT-X-MEDIA:"))) {
            NSDictionary *a = attributes(v);
            NSString *g = a[@"GROUP-ID"];
            if ([a[@"TYPE"] isEqual:@"AUDIO"] && g && (!sound[g] || [a[@"DEFAULT"] isEqual:@"YES"]))
                sound[g] = a[@"URI"] ? address(a[@"URI"], base) : (id)[NSNull null];
        } else if (![l hasPrefix:@"#"] && next) {
            SOWVariant *x = [[SOWVariant new] autorelease];
            x->url = [address(l, base) retain];
            x->rate = [next[@"AVERAGE-BANDWIDTH"] ?: next[@"BANDWIDTH"] doubleValue];
            x->height = [[[next[@"RESOLUTION"] componentsSeparatedByString:@"x"] lastObject] intValue];
            x->codecs = [[next[@"CODECS"] ?: @"" lowercaseString] retain];
            x->group = [next[@"AUDIO"] retain];
            if (x->url) [found addObject:x];
            next = nil;
        }
    }
    // Only what we can decode; of the kinds of video the one with the most hardware behind it, and never two kinds in
    // turn.
    BOOL (^plays)(SOWVariant *) = ^BOOL(SOWVariant *x) {
        for (NSString *c in [x->codecs componentsSeparatedByString:@","]) {
            c = [c stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (c.length && !SOWCanPlay([NSString stringWithFormat:@"video/mp4; codecs=\"%@\"", c], NO)) return NO;
        }
        return x->height <= 1088;
    };
    BOOL (^pictured)(SOWVariant *) = ^BOOL(SOWVariant *x) {
        return x->height || [x->codecs containsString:@"avc"] || [x->codecs containsString:@"hvc"] ||
               [x->codecs containsString:@"hev"];
    };
    NSMutableArray *use = [NSMutableArray array];
    BOOL film = NO, h264 = NO;
    for (SOWVariant *x in found) {
        if (plays(x)) {
            film |= pictured(x);
            h264 |= [x->codecs containsString:@"avc"];
        }
    }
    for (SOWVariant *x in found)
        if (plays(x) && (!film || pictured(x)) && (!h264 || [x->codecs containsString:@"avc"])) [use addObject:x];
    if (!use.count) {
        why = [found.count ? @"none of its qualities can be decoded here" : @"its playlist is empty" retain];
        return self;
    }
    variants = [[use sortedArrayUsingComparator:^NSComparisonResult(SOWVariant *a, SOWVariant *b) {
        return a->rate < b->rate ? -1 : a->rate > b->rate;
    }] retain];
    variant = 0;
    for (int i = 0; i < variants.count; i++) {
        SOWVariant *x = variants[i];
        if (x->rate < 3e6 && x->height <= 720) variant = i;
    }
    SOWVariant *x = variants[variant];
    SOWLane *l = lanes[0] = [SOWLane new];
    l->url = [x->url retain];
    id s = x->group ? sound[x->group] : nil;
    if (s && s != [NSNull null] && ![s isEqual:x->url]) {
        l = lanes[1] = [SOWLane new];
        l->url = [s retain];
    }
    LOG("stream: %lu qualities, begins with %d lines, %.0f kbit/s, sound %s", (unsigned long)variants.count, x->height,
        x->rate / 1000, lanes[1] ? "apart" : "with the pictures");
    [self pump];
    return self;
}

- (void)dealloc {
    [file release];
    [lanes[0] release];
    [lanes[1] release];
    [movie release];
    [why release];
    [variants release];
    [chunks release];
    [offsets release];
    [keys release];
    [super dealloc];
}

- (void)tell {
    if (file->news) file->news();
}

- (void)fail:(NSString *)w {
    if (why) return;
    why = [w retain];
    LOG("stream: %s", w.UTF8String);
    if (ready && !file->failure) {
        file->failure = [[NSError errorWithDomain:NSURLErrorDomain
                                             code:NSURLErrorResourceUnavailable
                                         userInfo:@{NSLocalizedDescriptionKey : w}] retain];
    }
    dispatch_async(file->work, ^{ [self tell]; });
}

- (NSData *)read:(uint64_t)at length:(size_t)n {
    for (SOWChunk *c in chunks.reverseObjectEnumerator) {
        if (at >= c->from) {
            return at + n <= c->from + c->data.length
                       ? [c->data subdataWithRange:NSMakeRange((NSUInteger)(at - c->from), n)]
                       : nil;
        }
    }
    return nil;
}

- (void)list:(NSArray *)lines of:(NSURL *)base for:(SOWLane *)l {
    NSString *w = nil;
    NSArray *a = segments(lines, base, l, &w);
    if (!a) {
        [self fail:w];
        return;
    }
    if (!a.count) return;
    SOWSegment *first = a[0], *last = a.lastObject;
    BOOL begins = !l->segments;
    l->changed = begins || ((SOWSegment *)l->segments.lastObject)->number != last->number;
    [l->segments release];
    l->segments = [a retain];
    l->looked = wall();
    if (l == lanes[0]) {
        live = l->live;
        if (!live && movie && isinf(movie->length)) movie->length = last->start + last->length;
        from = first->start;
        edge = last->start + last->length;
        target = l->target;
    }
    if (begins && l == lanes[0]) {
        if (live) {
            double to = MAX(from, edge - 3 * target);
            for (SOWSegment *s in a)
                if (s->start <= to + 0.01) start = s->start;
        }
        l->end = start;
    }
    if (begins && l == lanes[0]) {
        for (SOWSegment *s in a)
            if (s->start <= start + 0.01) l->next = s->number;
        if (lanes[1] && ((SOWLane *)lanes[1])->segments) [self align:lanes[1]];
    } else if (begins) {
        [self align:l];
    }
}

// A list that joins later: its segments get the times of the pictures' list, by their numbers, which run side by side
// in live streams.
- (void)align:(SOWLane *)l {
    SOWLane *v = lanes[0];
    if (l == v || !v->segments || !l->segments) return;
    double move = 0, to = MAX(v->end, start);
    if (live) {
        SOWSegment *a = l->segments.lastObject, *b = v->segments.lastObject;
        move = b->start + b->length - a->start - a->length;
        for (SOWSegment *s in v->segments)
            if (s->number == a->number) move = s->start + s->length - a->start - a->length;
    }
    for (SOWSegment *s in l->segments)
        s->start += move;
    [self aim:l at:to];
}

- (void)aim:(SOWLane *)l at:(double)to {
    if (!l->segments.count) return;
    l->next = ((SOWSegment *)l->segments[0])->number;
    for (SOWSegment *s in l->segments)
        if (s->start <= to + 0.05) {
            l->next = s->number;
            l->end = s->start;
        }
}

// Its playlist, for the first time or once more
- (void)load:(SOWLane *)l {
    l->listing = YES;
    NSURL *u = l->url;
    double asked = wall();
    [file get:u
          from:0
        length:0
          done:^(NSData *d, NSURL *at, double s) {
              l->listing = NO;
              l->looked = asked;
              if (u == l->url) {
                  if (!d) {
                      l->reads++;
                      LOG("stream: a playlist did not come (%d)", l->reads);
                      if (l->reads > 5) [self fail:@"its playlist does not come"];
                  } else {
                      l->reads = 0; [self list:linesOf(d) of:at ?: u for:l];
                  }
              }
              [self pump];
              [self tell];
          }];
}

- (void)get:(SOWSegment *)s for:(SOWLane *)l {
    l->busy = YES;
    int t = turn;
    void (^over)(BOOL, BOOL) = [[^(BOOL ok, BOOL again) {
        if (t == turn) {
            l->busy = NO;
            if (ok || !again || ++l->failures > 3) {
                if (!ok && !live && !again) {
                    [self fail:@"a part of it cannot be read"];
                } else if (!ok) {
                    LOG("stream: part %lld left out", s->number);
                    if (!live && l->failures > 3) [self fail:@"a part of it does not come"];
                }
                l->failures = 0;
                l->next = s->number + 1;
                l->end = s->start + s->length;
            }
        }
        [self pump];
        [self tell];
    } copy] autorelease];
    void (^body)(void) = [[^{
        [file get:s->url
              from:s->from
            length:s->size
              done:^(NSData *d, NSURL *at, double sec) {
                  if (!d) {
                      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), file->work, ^{
                          @autoreleasepool {
                              over(NO, YES);
                          }
                      });
                      return;
                  }
                  if (t != turn) {
                      over(NO, YES);
                      return;
                  }
                  if (sec > 0.005 && l == lanes[0]) {
                      double now = d.length * 8 / sec;
                      speed = speed ? speed * 0.6 + now * 0.4 : now;
                      LOG("stream: part %lld, %.1f s, %lu KB in %.2f s", s->number, s->length,
                          (unsigned long)d.length / 1024, sec);
                  }
                  if (s->key) {
                      NSData *k = keys[s->key.absoluteString];
                      NSMutableData *x = [NSMutableData dataWithLength:d.length + 16];
                      size_t n = 0;
                      if (k.length != 16 || CCCrypt(kCCDecrypt, kCCAlgorithmAES128, kCCOptionPKCS7Padding, k.bytes, 16,
                                                    s->iv.bytes, d.bytes, d.length, x.mutableBytes, x.length, &n)) {
                          over(NO, NO);
                          return;
                      }
                      x.length = n;
                      d = x;
                  }
                  over([self add:d of:s to:l], NO);
              }];
    } copy] autorelease];
    void (^mapped)(void) = [[^{
        if (!s->map || (l->init && [s->map isEqual:l->mapURL] && s->mapFrom == l->mapFrom)) {
            body();
            return;
        }
        [file get:s->map
              from:s->mapFrom
            length:s->mapSize
              done:^(NSData *d, NSURL *at, double sec) {
                  if (!d) {
                      over(NO, YES);
                      return;
                  }
                  SOWBox moov;
                  if (!SOWFindBox((SOWBox){d.bytes, (uint8_t *)d.bytes + d.length}, &moov, 'moov')) {
                      over(NO, NO);
                      return;
                  }
                  SOWMovie *m = SOWReadMovie(moov);
                  if (!m || m->protected) {
                      [self fail:m || !l->init ? @"it is protected, or nothing in it can be played"
                                               : @"its description cannot be read"];
                      over(NO, NO);
                      return;
                  }
                  [l->init release];
                  l->init = [m retain];
                  [l->mapURL release];
                  l->mapURL = [s->map retain];
                  l->mapFrom = s->mapFrom;
                  body();
              }];
    } copy] autorelease];
    if (!s->key || keys[s->key.absoluteString]) {
        mapped();
        return;
    }
    [file get:s->key
          from:0
        length:0
          done:^(NSData *d, NSURL *at, double sec) {
              if (d.length != 16) {
                  over(NO, YES);
                  return;
              }
              keys[s->key.absoluteString] = d;
              mapped();
          }];
}

- (void)pump {
    // Later the player's clock comes by
    if (why || file->closed) return;
    if (!ready && !ticking) {
        ticking = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), file->work, ^{
            @autoreleasepool {
                ticking = NO;
                [self pump];
            }
        });
    }
    for (int i = 0; i < 2; i++) {
        SOWLane *l = lanes[i];
        if (!l) continue;
        double age = wall() - l->looked, playing = isnan(at) ? start : at;
        if (!l->listing && (!l->segments ? age > 1 : l->live && age > (l->changed ? l->target : l->target / 2)))
            [self load:l];
        if (l->busy || l->switching || !l->segments || (i && !((SOWLane *)lanes[0])->segments)) continue;
        if (l->end > playing + AHEAD) continue;
        SOWSegment *s = nil;
        for (SOWSegment *x in l->segments) {
            if (x->number >= l->next) {
                s = x;
                break;
            }
        }
        if (!s) {
            if (!l->live) {
                l->whole = YES;
                whole = (!lanes[0] || ((SOWLane *)lanes[0])->whole) && (!lanes[1] || ((SOWLane *)lanes[1])->whole);
            }
            continue;
        }
        l->whole = whole = NO;
        if (s->hole) {
            l->next = s->number + 1;
            l->end = s->start + s->length;
            continue;
        }
        if (!i && variants.count > 1 && ready && !l->listing && [self choose:l->end - playing]) continue; [self get:s for:l];
    }
}

// Another quality, by the speed at which the last parts came and how much is in store. The new list goes on at the
// same time or number.
- (BOOL)choose:(double)store {
    int to = 0;
    for (int i = 0; i < variants.count; i++) {
        SOWVariant *x = variants[i];
        if (x->rate < speed * (i > variant ? 0.6 : 0.8)) to = i;
    }
    if (!speed || to == variant || (to > variant && store < 10) || (to < variant && store > 20)) return NO;
    SOWVariant *x = variants[to];
    LOG("stream: %d lines at %.0f kbit/s from here on (%.0f kbit/s come in, %.0f s in store)", x->height,
        x->rate / 1000, speed / 1000, store);
    variant = to;
    SOWLane *l = lanes[0];
    [l->url autorelease];
    l->url = [x->url retain];
    NSArray *old = l->segments;
    int64_t next = l->next;
    double end = l->end;
    l->listing = l->switching = YES;
    NSURL *u = l->url;
    int t = turn;
    [file get:u
          from:0
        length:0
          done:^(NSData *d, NSURL *at_, double s) {
              l->listing = l->switching = NO;
              NSString *w = nil;
              NSArray *a = nil;
              if (d && t == turn) {
                  NSArray *was = l->segments;
                  l->segments = nil;
                  a = segments(linesOf(d), at_ ?: u, l, &w);
                  l->segments = was;
              }
              if (a.count) {
                  if (l->live) {
                      SOWSegment *f = a[0], *z = old.lastObject;
                      double move = z->start + (f->number - z->number) * l->target;
                      for (SOWSegment *o in old) {
                          for (SOWSegment *n in a) {
                              if (o->number == n->number) {
                                  move = o->start - n->start;
                                  goto found;
                              }
                          }
                      }
                  found:
                      for (SOWSegment *n in a)
                          n->start += move;
                      l->next = next;
                  } else {
                      l->next = ((SOWSegment *)a.lastObject)->number + 1;
                      for (SOWSegment *n in a.reverseObjectEnumerator)
                          if (n->start + n->length / 2 > end) l->next = n->number;
                  }
                  [l->segments release];
                  l->segments = [a retain];
                  l->looked = wall();
                  l->changed = YES;
                  [l->init release];
                  l->init = nil;
              }
              [self pump];
          }];
    return YES;
}

- (SOWMovieTrack *)track:(int)k format:(CMFormatDescriptionRef)f size:(CGSize)size index:(uint16_t *)index {
    if (!movie) {
        movie = [SOWMovie new];
        movie->tracks = [NSMutableArray new];
        movie->length = live ? INFINITY : edge;
    }
    SOWMovieTrack *t = nil;
    for (SOWMovieTrack *x in movie->tracks)
        if (x->video == !k) t = x;
    if (!t) {
        if (ready || !f) return nil;
        t = [[SOWMovieTrack new] autorelease];
        t->number = k + 1;
        t->video = !k;
        t->scale = HZ;
        t->turn = CGAffineTransformIdentity;
        t->size = size;
        t->format = (void *)CFRetain(f);
        t->formats = [NSMutableArray new];
        t->asset = movie;
        [movie->tracks insertObject:t atIndex:k ? movie->tracks.count : 0];
    }
    if (f) {
        NSUInteger i = 0;
        while (i < t->formats.count && !CMFormatDescriptionEqual((CMFormatDescriptionRef)t->formats[i], f))
            i++;
        if (i == t->formats.count) [t->formats addObject:(id)f];
        *index = i;
    } else {
        *index = MAX(t->formats.count, 1) - 1;
    }
    return t;
}

- (BOOL)add:(NSData *)d of:(SOWSegment *)s to:(SOWLane *)lane {
    const uint8_t *p = d.bytes;
    struct piece x = {[NSMutableData dataWithCapacity:d.length]};
    BOOL ok = NO;
    if (d.length < 8) return NO;
    if (p[0] == 0x47 && (d.length < 189 || p[188] == 0x47))
        ok = transport(d, &x);
    else if (!memcmp(p, "ID3", 3) || (p[0] == 0xff && (p[1] & 0xf6) == 0xf0))
        ok = plainSound(d, &x);
    else
        ok = fragments(d, lane->init, &x);
    if (ok) {
        // The stream's clock starts anywhere; at the first part, and after each discontinuity, its place on ours
        // comes from the list. Sound and pictures share it.
        int64_t first = INT64_MAX, want = llround(s->start * HZ);
        for (int k = 0; k < 2; k++)
            if (x.n[k]) first = MIN(first, x.s[k][0].decode + (k ? 0 : x.s[k][0].shift));
        NSNumber *part = @(s->part), *o = offsets[part];
        int64_t move = o ? o.longLongValue : want - first;
        if (o) {
            int64_t away = first + move - want, turns = llround((double)away / (1ll << 33));
            move -= turns * (1ll << 33);
            if (llabs(first + move - want) > 60ll * HZ) {
                LOG("stream: the times jump by %.1f s in part %lld", (double)(first + move - want) / HZ, s->number);
                move = want - first;
                o = nil;
            }
        }
        if (!o) offsets[part] = @(move);
        SOWChunk *c = [[SOWChunk new] autorelease];
        c->from = place;
        c->data = [x.out retain];
        c->end = s->start + s->length;
        [chunks addObject:c];
        place += x.out.length;
        for (int k = 0; k < 2; k++) {
            if (!x.n[k] || (k == 1 && lane == lanes[0] && lanes[1]) || (k == 0 && lane != lanes[0])) continue;
            uint16_t index = 0;
            SOWMovieTrack *t = [self track:k format:x.format[k] size:x.size index:&index];
            if (!t) continue;
            for (size_t i = 0; i < x.n[k]; i++) {
                // sound that is there already
                SOWSample q = x.s[k][i];
                q.at += c->from;
                q.decode += move;
                q.format = index;
                if (t->count && q.decode + q.duration / 2 < t->next && k) continue;
                if (!(t->count & (t->count - 1))) {
                    SOWSample *more = realloc(t->samples, MAX(t->count * 2, 1) * sizeof q);
                    if (!more) break;
                    t->samples = more;
                }
                t->samples[t->count++] = q;
                t->next = q.decode + q.duration;
            }
        }
        BOOL both = !lanes[1];
        for (SOWMovieTrack *t in movie->tracks)
            both |= !t->video;
        BOOL pictures = !lanes[1];
        for (SOWMovieTrack *t in movie->tracks)
            pictures |= t->video;
        if (!ready && both && pictures) {
            ready = YES;
            LOG("stream: %s, starts at %.1f of %.1f s", live ? "live" : "recorded", start, edge);
        }
    }
    for (int k = 0; k < 2; k++) {
        if (x.format[k]) CFRelease(x.format[k]);
        free(x.s[k]);
    }
    return ok;
}

- (void)keep:(double)now {
    at = now;
    [self pump];
    BOOL gone = NO;
    while (chunks.count > 2 && ((SOWChunk *)chunks[0])->end < now - BEHIND) {
        [chunks removeObjectAtIndex:0];
        gone = YES;
    }
    cutting |= gone;
}

- (void)cut:(size_t *)first {
    first[0] = first[1] = 0;
    if (!cutting) return;
    cutting = NO;
    uint64_t least = chunks.count ? ((SOWChunk *)chunks[0])->from : place;
    int i = 0;
    for (SOWMovieTrack *t in movie->tracks) {
        size_t n = 0;
        while (n < t->count && t->samples[n].at < least)
            n++;
        if (n) {
            memmove(t->samples, t->samples + n, (t->count - n) * sizeof *t->samples);
            t->count -= n;
            void *less =
                realloc(t->samples, MAX(1, 1ul << (64 - __builtin_clzl(MAX(t->count, 1)))) * sizeof *t->samples);
            if (less) t->samples = less;
        }
        if (i < 2) first[i++] = n;
    }
}

- (void)jump:(double)to {
    at = to;
    double have = -INFINITY, end = INFINITY;
    for (SOWMovieTrack *t in movie->tracks) {
        if (!t->count) {
            have = INFINITY;
            break;
        }
        SOWSample *a = &t->samples[0];
        have = MAX(have, (double)(a->decode + a->shift) / HZ);
        end = MIN(end, (double)t->next / HZ);
    }
    // It is on its way
    for (int i = 0; i < 2; i++) {
        SOWLane *l = lanes[i];
        if (l && l->busy) {
            for (SOWSegment *x in l->segments)
                if (x->number == l->next) end = MAX(end, lanes[1] ? end : x->start + x->length);
        }
    }
    if (to >= have - 0.1 && to < end) return;
    turn++;
    [chunks removeAllObjects];
    cutting = NO;
    for (SOWMovieTrack *t in movie->tracks) {
        t->count = 0;
        t->next = 0;
    }
    whole = NO;
    for (int i = 0; i < 2; i++) {
        SOWLane *l = lanes[i];
        if (l) {
            l->busy = l->whole = NO;
            l->failures = 0;
            [self aim:l at:to];
        }
    }
    [self pump];
}

- (CMTimeRange)loaded {
    double a = -INFINITY, b = INFINITY;
    for (SOWMovieTrack *t in movie->tracks) {
        if (!t->count) return kCMTimeRangeZero;
        a = MAX(a, (double)(t->samples[0].decode + t->samples[0].shift) / HZ);
        b = MIN(b, (double)t->next / HZ);
    }
    if (!(b > a)) return kCMTimeRangeZero;
    if (a < 0.15) a = 0;
    if (whole && !live && movie->length - b < 0.5) b = movie->length;
    return CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds(a, HZ), CMTimeMakeWithSeconds(b, HZ));
}

@end
