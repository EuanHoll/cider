// Playlists of HTTP Live Streaming: reading them, and the lists of variants and segments they become.
#import "hlsparts.h"

@implementation SOWSegment

- (void)dealloc {
    [url release];
    [map release];
    [key release];
    [iv release];
    [super dealloc];
}

@end

@implementation SOWVariant

- (void)dealloc {
    [url release];
    [group release];
    [codecs release];
    [super dealloc];
}

@end

@implementation SOWLane

- (void)dealloc {
    [url release];
    [mapURL release];
    [segments release];
    [init release];
    [super dealloc];
}

@end

NSURL *address(NSString *s, NSURL *base) {
    NSURL *u = [NSURL URLWithString:s relativeToURL:base];
    if (!u) {
        u = [NSURL
            URLWithString:[s stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet
                                                                                    URLFragmentAllowedCharacterSet]]
            relativeToURL:base];
    }
    return u.absoluteURL;
}

// NAME=value,NAME="a value, with commas"
NSDictionary *attributes(NSString *s) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    NSUInteger i = 0, n = s.length;
    while (i < n) {
        NSRange e = [s rangeOfString:@"=" options:0 range:NSMakeRange(i, n - i)];
        if (!e.length) break;
        NSString *k = [[s substringWithRange:NSMakeRange(i, e.location - i)]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        i = e.location + 1;
        BOOL quoted = i < n && [s characterAtIndex:i] == '"';
        if (quoted) i++;
        NSRange q = [s rangeOfString:quoted ? @"\"" : @"," options:0 range:NSMakeRange(i, n - i)];
        NSUInteger to = q.length ? q.location : n;
        d[k] = [s substringWithRange:NSMakeRange(i, to - i)];
        i = to;
        if (quoted) {
            q = [s rangeOfString:@"," options:0 range:NSMakeRange(MIN(i, n), n - MIN(i, n))];
            i = q.length ? q.location : n;
        }
        i++;
    }
    return d;
}

NSString *after(NSString *line, NSString *tag) {
    return [line hasPrefix:tag] ? [line substringFromIndex:tag.length] : nil;
}

NSArray *linesOf(NSData *d) {
    NSString *t = [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease]
                      ?: [[[NSString alloc] initWithData:d encoding:NSISOLatin1StringEncoding] autorelease];
    NSMutableArray *a = [NSMutableArray array];
    for (NSString *l in [t componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        l = [l stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (l.length) [a addObject:l];
    }
    return a;
}

static NSData *hex(NSString *s) {
    if ([s.lowercaseString hasPrefix:@"0x"]) s = [s substringFromIndex:2];
    if (s.length > 32) return nil;
    uint8_t b[16] = {0};
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:s.length - 1 - i];
        int v = c <= '9' ? c - '0' : (c | 32) - 'a' + 10;
        b[15 - i / 2] |= v << i % 2 * 4;
    }
    return [NSData dataWithBytes:b length:16];
}

// The segments of a list, or a reason why not. The times go on from the list before it, if there was one.
NSArray *segments(NSArray *lines, NSURL *base, SOWLane *lane, NSString **why) {
    NSMutableArray *a = [NSMutableArray array];
    double length = 0, at = 0;
    int64_t number = 0, byteAt = 0;
    int part = 0;
    uint64_t from = 0, size = 0, mapFrom = 0, mapSize = 0;
    NSURL *map = nil, *key = nil;
    NSData *iv = nil;
    NSString *v;
    BOOL hole = NO, ended = NO, recorded = NO;
    for (NSString *l in lines) {
        if ((v = after(l, @"#EXTINF:"))) {
            length = MAX(0, v.doubleValue);
        } else if ((v = after(l, @"#EXT-X-TARGETDURATION:"))) {
            lane->target = MAX(1, v.doubleValue);
        } else if ((v = after(l, @"#EXT-X-MEDIA-SEQUENCE:"))) {
            number = v.longLongValue;
        } else if ((v = after(l, @"#EXT-X-DISCONTINUITY-SEQUENCE:"))) {
            part = v.intValue;
        } else if ([l isEqual:@"#EXT-X-DISCONTINUITY"]) {
            part++;
        } else if ([l isEqual:@"#EXT-X-GAP"]) {
            hole = YES;
        } else if ([l isEqual:@"#EXT-X-ENDLIST"]) {
            ended = YES;
        } else if ([l isEqual:@"#EXT-X-PLAYLIST-TYPE:VOD"]) {
            recorded = YES;
        } else if ((v = after(l, @"#EXT-X-BYTERANGE:"))) {
            NSArray *p = [v componentsSeparatedByString:@"@"];
            size = [p[0] longLongValue];
            from = p.count > 1 ? [p[1] longLongValue] : byteAt;
        } else if ((v = after(l, @"#EXT-X-MAP:"))) {
            NSDictionary *d = attributes(v);
            map = address(d[@"URI"] ?: @"", base);
            NSArray *p = [d[@"BYTERANGE"] componentsSeparatedByString:@"@"];
            mapSize = p ? [p[0] longLongValue] : 0;
            mapFrom = p.count > 1 ? [p[1] longLongValue] : 0;
        } else if (
            (v = after(
                 l,
                 @"#EXT-X-KEY:"))) { // a key that lies open beside the film is part of the format; anything else is DRM
            NSDictionary *d = attributes(v);
            NSString *m = d[@"METHOD"], *f = d[@"KEYFORMAT"];
            key = nil;
            iv = nil;
            if ([m isEqual:@"NONE"]) continue;
            if (![m isEqual:@"AES-128"] || (f && ![f isEqual:@"identity"])) {
                *why = @"it is protected (DRM)";
                return nil;
            }
            key = address(d[@"URI"] ?: @"", base);
            iv = d[@"IV"] ? hex(d[@"IV"]) : nil;
        } else if (![l hasPrefix:@"#"]) {
            SOWSegment *s = [[SOWSegment new] autorelease];
            s->url = [address(l, base) retain];
            s->length = length;
            s->start = at;
            s->number = number++;
            s->part = part;
            s->from = from;
            s->size = size;
            s->hole = hole || !s->url;
            s->map = [map retain];
            s->mapFrom = mapFrom;
            s->mapSize = mapSize;
            if (key) {
                uint8_t b[16] = {0};
                for (int i = 0; i < 8; i++)
                    b[15 - i] = (uint64_t)s->number >> i * 8;
                s->key = [key retain];
                s->iv = [iv ?: [NSData dataWithBytes:b length:16] retain];
            }
            byteAt = from + size;
            at += length;
            size = from = 0;
            hole = NO;
            [a addObject:s];
        }
    }
    if (!a.count && !lane->segments) {
        *why = @"its playlist is empty";
        return nil;
    }
    if (a.count && lane->segments.count) { // where the new list stands beside the old one
        SOWSegment *first = a[0], *l = lane->segments.lastObject;
        double move = l->start + l->length + MAX(0, first->number - l->number - 1) * lane->target;
        BOOL found = NO;
        for (SOWSegment *o in lane->segments) {
            if (o->number == first->number) {
                move = o->start;
                found = YES;
                break;
            }
        }
        if (!found && first->number <= l->number) {
            for (SOWSegment *n in a) {
                if (n->number == ((SOWSegment *)lane->segments[0])->number) {
                    move = ((SOWSegment *)lane->segments[0])->start - n->start;
                    break;
                }
            }
        }
        for (SOWSegment *s in a)
            s->start += move;
    }
    lane->live = !ended && !recorded;
    return a;
}
