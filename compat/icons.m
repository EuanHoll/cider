// Safari keeps the icon of every site as a Windows .ico file with a few sizes in it. Darling reads those but cannot
// write them, so no site had an icon.
#include "interpose.h"
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>

@interface SOWIcon : NSObject {
@public
    CFMutableDataRef out;
    NSMutableArray *images;
}
@end

@implementation SOWIcon

- (void)dealloc {
    CFRelease(out);
    [images release];
    [super dealloc];
}

@end

static char key;

static SOWIcon *iconOf(CGImageDestinationRef d) { return d ? objc_getAssociatedObject((id)d, &key) : nil; }

static CGImageDestinationRef create(CFMutableDataRef data, CFStringRef type, size_t count, CFDictionaryRef options) {
    CGImageDestinationRef d = CGImageDestinationCreateWithData(data, type, count, options);
    if (d && data && type && CFEqual(type, CFSTR("com.microsoft.ico"))) {
        SOWIcon *i = [SOWIcon new];
        i->out = (void *)CFRetain(data);
        i->images = [NSMutableArray new];
        objc_setAssociatedObject((id)d, &key, i, OBJC_ASSOCIATION_RETAIN);
        [i release];
    }
    return d;
}

static void add(CGImageDestinationRef d, CGImageRef image, CFDictionaryRef properties) {
    SOWIcon *i = iconOf(d);
    if (!i)
        CGImageDestinationAddImage(d, image, properties);
    else if (image)
        [i->images addObject:(id)image];
}

// Six bytes, sixteen for each image, then the images. A PNG as it is counts as one.
static bool finalize(CGImageDestinationRef d) {
    SOWIcon *i = iconOf(d);
    if (!i) return CGImageDestinationFinalize(d);
    NSUInteger n = i->images.count;
    if (!n || n > 255) return false;
    uint32_t at = 6 + 16 * n;
    NSMutableData *all = [NSMutableData data];
    CFDataAppendBytes(i->out, (UInt8[]){0, 0, 1, 0, n, 0}, 6);
    for (id image in i->images) {
        size_t w = CGImageGetWidth((CGImageRef)image), h = CGImageGetHeight((CGImageRef)image);
        if (w > 256 || h > 256) return false;
        NSMutableData *png = [NSMutableData data];
        CGImageDestinationRef p = CGImageDestinationCreateWithData((CFMutableDataRef)png, CFSTR("public.png"), 1, NULL);
        if (!p) return false;
        CGImageDestinationAddImage(p, (CGImageRef)image, NULL);
        bool ok = CGImageDestinationFinalize(p);
        CFRelease(p);
        if (!ok || !png.length) return false;

        // 256 is written as 0
        struct __attribute__((packed)) {
            uint8_t w, h, colours, zero;
            uint16_t planes, bits;
            uint32_t size, at;
        } entry = {w, h, 0, 0, 1, 32, png.length, at};

        CFDataAppendBytes(i->out, (void *)&entry, sizeof entry);
        [all appendData:png];
        at += png.length;
    }
    CFDataAppendBytes(i->out, all.bytes, all.length);
    return true;
}

INTERPOSE(create, CGImageDestinationCreateWithData);
INTERPOSE(add, CGImageDestinationAddImage);
INTERPOSE(finalize, CGImageDestinationFinalize);

// Safari notes in a database which icons it has and never loads those again, also when the picture itself is gone:
// its site then keeps a letter for good. Such notes go before Safari reads them, and the icon is loaded again at the
// next visit. A picture's name is the MD5 of the note's.
extern int sqlite3_open_v2(const char *, void **, int, const char *),
    sqlite3_prepare_v2(void *, const char *, int, void **, const char **), sqlite3_step(void *),
    sqlite3_finalize(void *), sqlite3_close(void *), sqlite3_bind_text(void *, int, const char *, int, void *);
extern const unsigned char *sqlite3_column_text(void *, int);

__attribute__((constructor)) static void SOWForgetLostIcons(void) {
    if (getenv("SOW_SERVICE") || !strstr(getprogname(), "Safari") || !getenv("HOME")) return;
    char base[PATH_MAX], path[PATH_MAX];
    void *db = NULL, *q = NULL;
    snprintf(base, sizeof base, "%s/Library/SafariTechnologyPreview/Favicon Cache/favicons", getenv("HOME"));
    snprintf(path, sizeof path, "%s.db", base);
    if (access(path, W_OK) || sqlite3_open_v2(path, &db, 2, NULL)) {
        if (db) sqlite3_close(db);
        return;
    }
    NSAutoreleasePool *pool = [NSAutoreleasePool new];
    NSMutableArray *lost = [NSMutableArray array];
    if (!sqlite3_prepare_v2(db, "SELECT uuid FROM icon_info", -1, &q, NULL)) {
        while (sqlite3_step(q) == 100) {
            const char *u = (const char *)sqlite3_column_text(q, 0);
            if (!u) continue;
            unsigned char d[16];
            CC_MD5(u, (CC_LONG)strlen(u), d);
            int n = snprintf(path, sizeof path, "%s/", base);
            for (int i = 0; i < 16; i++)
                n += snprintf(path + n, sizeof path - n, "%02X", d[i]);
            if (access(path, F_OK)) [lost addObject:[NSString stringWithUTF8String:u]];
        }
    }
    sqlite3_finalize(q);
    const char *drop[] = {"DELETE FROM icon_info WHERE uuid = ?", "DELETE FROM page_url WHERE uuid = ?"};
    for (NSString *u in lost) {
        for (int i = 0; i < 2; i++) {
            q = NULL;
            if (sqlite3_prepare_v2(db, drop[i], -1, &q, NULL)) continue;
            sqlite3_bind_text(q, 1, u.UTF8String, -1, (void *)-1);
            sqlite3_step(q);
            sqlite3_finalize(q);
        }
    }
    sqlite3_close(db);
    if (lost.count && getenv("SOW_LOG"))
        fprintf(stderr, "[icons] %lu lost ones will be loaded again\n", (unsigned long)lost.count);
    [pool release];
}
