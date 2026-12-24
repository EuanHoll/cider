// Windows' clipboard as a Mac's general pasteboard.
#import "CoreGraphicsBackend.h"

@implementation WindowsClipboard
@synthesize source = _source;
static NSString *const text = @"public.utf8-plain-text", *const html = @"public.html", *const png = @"public.png",
                       *const tiff = @"public.tiff";
static NSString *const names = @"NSFilenamesPboardType", *const file = @"public.file-url";

static NSString *escaped(NSString *s) {
    for (NSArray *p in @[ @[ @"&", @"&amp;" ], @[ @"<", @"&lt;" ], @[ @"\"", @"&quot;" ] ])
        s = [s stringByReplacingOccurrencesOfString:p[0] withString:p[1]];
    return s;
}

- (NSInteger)changeCount {
    return W(WIN_CLIPBOARD);
}

- (void)bumpChangeCount {
}

- (BOOL)ownsSelection {
    return _own != 0 && _own == W(WIN_CLIPBOARD);
}

- (void)acquire {
}

// UTF-8, but Darling's AppKit writes strings of other types than text as UTF-16
- (NSString *)string:(NSString *)type from:(NSArray *)types {
    NSData *d = [types containsObject:type] ? [_source selectionDataForType:type] : nil;
    if (![d length]) return nil;
    return [[[NSString alloc] initWithData:d
                                  encoding:memchr([d bytes], 0, [d length]) ? NSUTF16LittleEndianStringEncoding
                                                                            : NSUTF8StringEncoding] autorelease];
}

// Windows gets everything at once, not when a program asks for it
- (void)setLocalTypes:(NSArray *)types {
    NSString *s = [self string:text from:types], *h = [self string:html from:types],
             *link = [self string:@"public.url" from:types];
    NSData *picture = nil;
    NSMutableData *u = nil;
    for (NSString *t in @[ png, tiff ])
        if (!picture && [types containsObject:t]) picture = [_source selectionDataForType:t];
    if (link && !h && !picture) {
        h = [NSString stringWithFormat:@"<a href=\"%@\">%@</a>", escaped(link),
                                       escaped([self string:@"public.url-name" from:types] ?: link)];
    }
    if (s ?: (s = picture ? nil : link)) {
        s = [s stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
        s = [s stringByReplacingOccurrencesOfString:@"\n" withString:@"\r\n"];
        u = [NSMutableData dataWithLength:[s length] * 2];
        [s getCharacters:[u mutableBytes] range:NSMakeRange(0, [s length])];
    }
    if (![u length] && ![h length] && ![picture length]) return;
    NSData *d = [h dataUsingEncoding:NSUTF8StringEncoding];
    struct win_clip all[CLIP_KINDS] = {
        {[u bytes], [u length]}, {[d bytes], [d length]}, {[picture bytes], [picture length]}};
    W(WIN_COPY, .p = all);
    _own = _seen = W(WIN_CLIPBOARD);
}

- (void)relinquish {
    _own = 0;
}

- (NSArray *)remoteTypes {
    int64_t has = [self ownsSelection] ? 0 : W(WIN_CLIPBOARD, .a = 1);
    NSMutableArray *all = [NSMutableArray array];
    if (has >> CLIP_FILES & 1) [all addObject:names];
    if (has >> CLIP_TEXT & 1) [all addObject:text];
    if (has >> CLIP_HTML & 1) [all addObject:html];
    if (has >> CLIP_PICTURE & 1) [all addObject:png];
    return all;
}

- (NSData *)remoteDataForType:(NSString *)type {
    if ([type isEqualToString:names] || [type isEqualToString:file]) { // files that were copied in Explorer
        int64_t n = W(WIN_PASTE, .b = CLIP_FILES);
        if (n <= 0) return nil;
        NSMutableData *d = [NSMutableData dataWithLength:n];
        n = MIN(n, W(WIN_PASTE, .b = CLIP_FILES, .p = [d mutableBytes], .a = n));
        NSMutableArray *all = [NSMutableArray array];
        for (const char *p = [d bytes], *end = p + n; p < end; p += strnlen(p, end - p) + 1) {
            NSString *s = [NSString stringWithUTF8String:p];
            if (s) [all addObject:s];
        }
        if (![all count]) return nil;
        return type == file || [type isEqualToString:file]
                   ? [[[NSURL fileURLWithPath:all[0]] absoluteString] dataUsingEncoding:NSUTF8StringEncoding]
                   : [NSPropertyListSerialization dataWithPropertyList:all
                                                                format:NSPropertyListXMLFormat_v1_0
                                                               options:0
                                                                 error:NULL];
    }
    int kind = [type isEqualToString:text]   ? CLIP_TEXT
               : [type isEqualToString:html] ? CLIP_HTML
               : [type isEqualToString:png]  ? CLIP_PICTURE
                                             : -1;
    int64_t n = W(WIN_PASTE, .b = kind);
    if (n <= 0) return nil;
    NSMutableData *d = [NSMutableData dataWithLength:n];
    [d setLength:MIN(n, W(WIN_PASTE, .b = kind, .p = [d mutableBytes], .a = n))];
    if (kind != CLIP_TEXT) return d;
    return [[[NSString stringWithCharacters:[d bytes] length:[d length] / 2]
        stringByReplacingOccurrencesOfString:@"\r\n"
                                  withString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
}

- (void)setHostChangeHandler:(void (^)(void))h {
    h = [h copy];
    [_changed release];
    _changed = h;
}

- (void)check {
    int64_t now = W(WIN_CLIPBOARD);
    if (now == _seen) return;
    _seen = now;
    if (_own) {
        _own = 0;
        [_source selectionLost];
    }
    if (_changed) _changed();
}

@end
