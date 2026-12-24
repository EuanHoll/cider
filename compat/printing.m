// Printing. The Mac's print panel and printers are not here: the pages become a PDF, which Windows opens in the
// program that it has for them; that can print.
#include "interpose.h"
#import "sow.h"
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#import <ApplicationServices/ApplicationServices.h>

// WebKit gives the finished pages, a PDF of its own, to PDFKit to draw them on the paper. Darling's PDFKit is empty,
// but that PDF is just what is wanted.
static NSData *pages;

static id document(id self, SEL s, NSData *d) {
    @synchronized([NSPrintOperation class]) {
        [pages release];
        pages = [d copy];
    }
    return [self init];
}

// More than it asks for
static NSUInteger count(id self, SEL s) { return 1000; }

// Nothing to draw
static id noPage(id self, SEL s, NSUInteger i) { return nil; }

static char fileKey;
static BOOL (*old_run)(id, SEL);

// Instead of the panel; not for "Export as PDF", which says itself where to
static BOOL confirmed(NSPrintOperation *self, SEL s) {
    NSMutableDictionary *d = self.printInfo.dictionary;
    if ([d[NSPrintJobDisposition] isEqual:NSPrintSaveJob] && d[NSPrintJobSavingURL]) return YES;
    NSMutableString *name = [NSMutableString string];
    NSString *title = self.jobTitle.length ? self.jobTitle : @"Page";
    for (NSUInteger i = 0; i < title.length && name.length < 60; i++) {
        unichar c = [title characterAtIndex:i];
        [name appendString:c < 32 || (c < 128 && strchr("\\/:*?\"<>|%", c))
                               ? @"-"
                               : [title substringWithRange:NSMakeRange(i, 1)]];
    }
    if ((name.length && ([name characterAtIndex:name.length - 1] & 0xfc00) == 0xd800))
        [name deleteCharactersInRange:NSMakeRange(name.length - 1, 1)];
    NSString *folder = [NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSString stringWithFormat:@"Print %@",
                                                                  [[NSUUID UUID].UUIDString substringToIndex:8]]];
    [[NSFileManager defaultManager] createDirectoryAtPath:folder
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    NSURL *to = [NSURL
        fileURLWithPath:[[folder
                            stringByAppendingPathComponent:
                                [name stringByTrimmingCharactersInSet:[NSCharacterSet
                                                                          characterSetWithCharactersInString:@" ."]]]
                            stringByAppendingPathExtension:@"pdf"]];
    d[NSPrintJobDisposition] = NSPrintSaveJob;
    d[NSPrintJobSavingURL] = to;
    objc_setAssociatedObject(self, &fileKey, to, OBJC_ASSOCIATION_RETAIN);
    return YES;
}

static BOOL run(NSPrintOperation *self, SEL s) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/PDFKit.framework/PDFKit", RTLD_LAZY);
        Class c = objc_getClass("PDFDocument");
        class_replaceMethod(c, @selector(initWithData:), (IMP)document, "@@:@");
        class_replaceMethod(c, sel_registerName("pageCount"), (IMP)count, "Q@:");
        class_replaceMethod(c, sel_registerName("pageAtIndex:"), (IMP)noPage, "@@:Q");
    });
    // WebKit makes the pages that these name, before it has said how many there are
    NSMutableDictionary *d = self.printInfo.dictionary;
    BOOL all = !d[NSPrintLastPage];
    if (all) {
        d[NSPrintFirstPage] = @1;
        d[NSPrintLastPage] = @(INT_MAX);
    }
    BOOL ok = old_run(self, s);
    if (all) {
        [d removeObjectForKey:NSPrintFirstPage];
        [d removeObjectForKey:NSPrintLastPage];
    }
    NSData *whole;
    @synchronized([NSPrintOperation class]) {
        whole = [pages autorelease];
        pages = nil;
    }
    NSURL *to = self.printInfo.dictionary[NSPrintJobSavingURL];
    if (ok && whole.length && [to isKindOfClass:[NSURL class]]) ok = [whole writeToURL:to atomically:YES];
    NSURL *made = [[objc_getAssociatedObject(self, &fileKey) retain] autorelease];
    if (!made) return ok;
    objc_setAssociatedObject(self, &fileKey, nil, OBJC_ASSOCIATION_RETAIN);
    [self.printInfo.dictionary removeObjectForKey:NSPrintJobSavingURL];
    self.printInfo.dictionary[NSPrintJobDisposition] = NSPrintSpoolJob;
    id w = [NSWorkspace sharedWorkspace];
    SEL open = sel_registerName("_ciderPDF:");
    if (ok && [w respondsToSelector:open]) [w performSelector:open withObject:made.path];
    return ok;
}

static BOOL (*old_begin)(id, SEL);

// The settings are made anew whenever they are asked for, without the file
static BOOL begin(NSPrintOperation *self, SEL s) {
    NSRange r = {0, 0};
    NSMutableDictionary *d = self.printInfo.dictionary;
    if ([d[NSPrintLastPage] integerValue] == INT_MAX && [self.view knowsPageRange:&r] && r.length < INT_MAX)
        d[NSPrintLastPage] = @(NSMaxRange(r) - 1);
    NSURL *to = self.printInfo.dictionary[NSPrintJobSavingURL];
    if (![to isKindOfClass:[NSURL class]]) return old_begin(self, s);
    PMPrintSession a = [self.printInfo PMPrintSession];
    PMPrintSettings b = [self.printInfo PMPrintSettings];
    PMPageFormat c = [self.printInfo PMPageFormat];
    if (self.jobTitle) PMPrintSettingsSetJobName(b, (CFStringRef)self.jobTitle);
    OSStatus e = PMSessionSetDestination(a, b, kPMDestinationFile, CFSTR("application/pdf"), (CFURLRef)to);
    if (!e) e = PMSessionBeginCGDocumentNoDialog(a, b, c);
    if (e) fprintf(stderr, "[printing] no PDF: %d\n", (int)e);
    return !e;
}

// WebKit gives its pages only to a thread that can wait for them, which AppKit makes for it.
static void modal(NSPrintOperation *self, SEL s, NSWindow *w, id delegate, SEL did, void *context) {
    [self retain];
    [delegate retain];
    [NSThread detachNewThreadWithBlock:^{
        @autoreleasepool {
            BOOL ok = [self runOperation];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (did) ((void (*)(id, SEL, id, BOOL, void *))objc_msgSend)(delegate, did, self, ok, context);
                [delegate release];
                [self release];
            });
        }
    }];
}

__attribute__((constructor)) static void SOWInstallPrinting(void) {
    Class c = objc_getClass("NSPrintOperation");
    Method m = class_getInstanceMethod(c, sel_registerName("_confirmedByPrintPanel")),
           r = class_getInstanceMethod(c, @selector(runOperation));
    if (m && r) {
        method_setImplementation(m, (IMP)confirmed);
        old_run = (void *)method_setImplementation(r, (IMP)run);
    }
    m = class_getInstanceMethod(c, sel_registerName("_beginPrintCoreDocument"));
    if (m) old_begin = (void *)method_setImplementation(m, (IMP)begin);
    class_replaceMethod(c, @selector(runOperationModalForWindow:delegate:didRunSelector:contextInfo:), (IMP)modal,
                        "v@:@@:^v");
}

// The page's process draws a PDF for printing. Darling's PDF contexts put no fonts into the file and mix up grey
// pictures, so text in most fonts did not show. Here it draws each page on a bitmap instead, with 300 points an inch,
// and the PDF gets those.
#include <zlib.h>

typedef struct {
    CGContextRef context;
    CGDataConsumerRef to;
    NSMutableData *out;
    NSMutableArray *offsets, *kids;
    CGRect box;
    double scale;
    size_t w, h;
} Paper;

static Paper *papers[8];
static NSLock *paperLock;

static Paper *paperOf(CGContextRef c) {
    for (int i = 0; i < 8; i++)
        if (papers[i] && papers[i]->context == c) return papers[i];
    return NULL;
}

static void add(Paper *p, NSString *s) { [p->out appendData:[s dataUsingEncoding:NSISOLatin1StringEncoding]]; }

static int object(Paper *p) {
    [p->offsets addObject:@(p->out.length)];
    int n = (int)p->offsets.count;
    add(p, [NSString stringWithFormat:@"%d 0 obj\n", n]);
    return n;
}

static CGContextRef newPDF(CGDataConsumerRef to, const CGRect *box, CFDictionaryRef info) {
    CGRect b = box ? *box : CGRectMake(0, 0, 612, 792);
    int slot = 0;
    if (!paperLock || !to || !(b.size.width > 0 && b.size.height > 0)) return CGPDFContextCreate(to, box, info);
    double scale = MIN(300 / 72., sqrt(60e6 / (b.size.width * b.size.height)));
    size_t w = MAX(1, round(b.size.width * scale)), h = MAX(1, round(b.size.height * scale));
    [paperLock lock];
    while (slot < 8 && papers[slot])
        slot++;
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef c = slot < 8 ? CGBitmapContextCreate(NULL, w, h, 8, w * 4, rgb,
                                                      kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little)
                              : NULL;
    CGColorSpaceRelease(rgb);
    if (c) {
        Paper *p = calloc(1, sizeof *p);
        *p = (Paper){c,
                     (CGDataConsumerRef)[(id)to retain],
                     [NSMutableData new],
                     [NSMutableArray new],
                     [NSMutableArray new],
                     b,
                     scale,
                     w,
                     h};
        [p->out appendBytes:"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n" length:15];
        papers[slot] = p;
    }
    [paperLock unlock];
    return c ?: CGPDFContextCreate(to, box, info);
}

static void beginPage(CGContextRef c, CFDictionaryRef info) {
    Paper *p = paperOf(c);
    if (!p) return CGPDFContextBeginPage(c, info);
    CGContextSaveGState(c);
    CGContextSetRGBFillColor(c, 1, 1, 1, 1);
    CGContextFillRect(c, CGRectMake(0, 0, p->w, p->h));
    CGContextScaleCTM(c, p->w / p->box.size.width, p->h / p->box.size.height);
    CGContextTranslateCTM(c, -p->box.origin.x, -p->box.origin.y);
}

// Rows of RGB as differences from the row above, deflated
static NSData *packed(Paper *p) {
    const uint8_t *from = CGBitmapContextGetData(p->context);
    size_t stride = CGBitmapContextGetBytesPerRow(p->context), row = p->w * 3 + 1;
    if (!from) return nil;
    NSMutableData *raw = [NSMutableData dataWithLength:row * p->h];
    uint8_t *to = raw.mutableBytes;
    for (size_t y = 0; y < p->h; y++) {
        const uint8_t *s = from + y * stride;
        uint8_t *d = to + y * row;
        *d++ = 2;
        for (size_t x = 0; x < p->w; x++, s += 4, d += 3) {
            for (int k = 0; k < 3; k++)
                d[k] = s[2 - k] - (y ? s[2 - k - (ptrdiff_t)stride] : 0);
        }
    }
    uLongf n = compressBound(raw.length);
    NSMutableData *z = [NSMutableData dataWithLength:n];
    if (compress2(z.mutableBytes, &n, to, raw.length, 3) != Z_OK) return nil;
    z.length = n;
    return z;
}

static void endPage(CGContextRef c) {
    Paper *p = paperOf(c);
    if (!p) return CGPDFContextEndPage(c);
    CGContextRestoreGState(c);
    CGContextFlush(c);
    @autoreleasepool {
        NSData *d = packed(p);
        int image = object(p);
        add(p, [NSString stringWithFormat:@"<< /Type /XObject /Subtype /Image /Width %zu /Height %zu /ColorSpace "
                                          @"/DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode /DecodeParms << "
                                          @"/Predictor 15 /Colors 3 /Columns %zu >> /Length %lu >>\nstream\n",
                                          p->w, p->h, p->w, (unsigned long)d.length]);
        if (d) [p->out appendData:d];
        add(p, @"\nendstream\nendobj\n");
        double W = p->box.size.width, H = p->box.size.height;
        NSString *draw = [NSString stringWithFormat:@"q %.3f 0 0 %.3f 0 0 cm /P Do Q", W, H];
        int content = object(p);
        add(p, [NSString stringWithFormat:@"<< /Length %lu >>\nstream\n%@\nendstream\nendobj\n",
                                          (unsigned long)draw.length, draw]);
        int page = object(p);
        add(p, [NSString stringWithFormat:@"<< /Type /Page /Parent PARENT 0 R /MediaBox [0 0 %.3f %.3f] /Resources << "
                                          @"/XObject << /P %d 0 R >> >> /Contents %d 0 R >>\nendobj\n",
                                          W, H, image, content]);
        [p->kids addObject:@(page)];
    }
}

static void closePDF(CGContextRef c) {
    Paper *p = paperOf(c);
    if (!p) return CGPDFContextClose(c);
    @autoreleasepool {
        // the pages name their parent before its number is known: it is written with as many characters
        int parent = (int)p->offsets.count + 1;
        NSData *mark = [@"PARENT" dataUsingEncoding:NSASCIIStringEncoding],
               *number = [[NSString stringWithFormat:@"%06d", parent] dataUsingEncoding:NSASCIIStringEncoding];
        for (NSNumber *k in p->kids) {
            NSUInteger at = [p->offsets[k.intValue - 1] unsignedIntegerValue];
            NSRange r = [p->out rangeOfData:mark options:0 range:NSMakeRange(at, MIN(200, p->out.length - at))];
            if (r.length) [p->out replaceBytesInRange:r withBytes:number.bytes];
        }
        object(p);
        NSMutableString *kids = [NSMutableString string];
        for (NSNumber *k in p->kids)
            [kids appendFormat:@"%@ 0 R ", k];
        add(p, [NSString stringWithFormat:@"<< /Type /Pages /Kids [%@] /Count %lu >>\nendobj\n", kids,
                                          (unsigned long)p->kids.count]);
        int root = object(p);
        add(p, [NSString stringWithFormat:@"<< /Type /Catalog /Pages %d 0 R >>\nendobj\n", parent]);
        NSUInteger table = p->out.length;
        add(p, [NSString stringWithFormat:@"xref\n0 %lu\n0000000000 65535 f \n", (unsigned long)p->offsets.count + 1]);
        for (NSNumber *o in p->offsets)
            add(p, [NSString stringWithFormat:@"%010lu 00000 n \n", o.unsignedLongValue]);
        add(p, [NSString stringWithFormat:@"trailer\n<< /Size %lu /Root %d 0 R >>\nstartxref\n%lu\n%%%%EOF\n",
                                          (unsigned long)p->offsets.count + 1, root, (unsigned long)table]);
        ((size_t (*)(id, SEL, const void *, size_t))objc_msgSend)((id)p->to, sel_registerName("putBytes:count:"),
                                                                  p->out.bytes, p->out.length);
    }
    [paperLock lock];
    for (int i = 0; i < 8; i++)
        if (papers[i] == p) papers[i] = NULL;
    [paperLock unlock];
    CGDataConsumerRelease(p->to);
    [p->out release];
    [p->offsets release];
    [p->kids release];
    free(p);
}

static void linkTo(CGContextRef c, CFURLRef u, CGRect r) {
    if (!paperOf(c)) CGPDFContextSetURLForRect(c, u, r);
}

static void linkName(CGContextRef c, CFStringRef n, CGRect r) {
    if (!paperOf(c)) CGPDFContextSetDestinationForRect(c, n, r);
}

static void nameHere(CGContextRef c, CFStringRef n, CGPoint q) {
    if (!paperOf(c)) CGPDFContextAddDestinationAtPoint(c, n, q);
}

// 1: PDF. WebKit begins no page otherwise
static __typeof__(CGContextGetType((CGContextRef)0)) kindOf(CGContextRef c) {
    return paperLock && paperOf(c) ? 1 : CGContextGetType(c);
}

INTERPOSE(kindOf, CGContextGetType);
INTERPOSE(newPDF, CGPDFContextCreate);
INTERPOSE(beginPage, CGPDFContextBeginPage);
INTERPOSE(endPage, CGPDFContextEndPage);
INTERPOSE(closePDF, CGPDFContextClose);
INTERPOSE(linkTo, CGPDFContextSetURLForRect);
INTERPOSE(linkName, CGPDFContextSetDestinationForRect);
INTERPOSE(nameHere, CGPDFContextAddDestinationAtPoint);

// Only there; the program's own PDFs stay as they are
__attribute__((constructor)) static void SOWInstallPaper(void) {
    const char *n = getprogname();
    if (n && strstr(n, "WebContent")) paperLock = [NSLock new];
}
