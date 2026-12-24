// Downloads. WebKit first loads a page, and asks for the load to go on as a download once it sees that it can't show
// it. Darling's network session can't do that and gave an error instead. Here the same transfer goes on, into the
// file that WebKit has chosen. Downloads that are stopped or break off give the data to go on with later, and
// downloads that begin as such or go on write to their file as well (Darling's keep everything in memory and can't go
// on).
#import "sow.h"
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
@interface NSURLSessionTask (SOWDownloads)
- (NSString *)_pathToDownloadTaskFile;
- (void)_finishWithError:(NSError *)e;
- (NSError *)_errorWithCode:(NSInteger)code description:(NSString *)text;
- (id)_delegateForTask:(NSURLSessionTask *)t respondingTo:(SEL)s; // the session's
- (void)_addDelegateBlock:(void (^)(void))b;
@end

// Stands for the page load from then on, under the same number.
// before: what an earlier try had got; own: there was no page load
@interface SOWDownload : NSURLSessionDownloadTask {
@public
    NSURLSessionTask *load;
    NSString *path;
    int file;
    int64_t told, before;
    CFAbsoluteTime toldAt;
    BOOL own, waits;
}
@end

// The name WebKit reads the data by; it adds its own next to it, so it has to be a property list as well
static NSString *const root = @"NSKeyedArchiveRootObjectKey";

// Only if the server can tell whether the file is still the same
static NSData *to_go_on(SOWDownload *l) {
    NSHTTPURLResponse *a = (id)l->load.response;
    NSURLRequest *q = l->load.currentRequest;
    if (![a isKindOfClass:NSHTTPURLResponse.class] || !l->path || a.statusCode / 100 != 2 ||
        (q.HTTPMethod && ![q.HTTPMethod isEqual:@"GET"]))
        return nil;
    NSString *tag = [a valueForHTTPHeaderField:@"ETag"], *date = [a valueForHTTPHeaderField:@"Last-Modified"],
             *ranges = [a valueForHTTPHeaderField:@"Accept-Ranges"];
    if ([tag hasPrefix:@"W/"]) tag = nil;
    struct stat st;
    if ((!tag && !date) || [ranges isEqual:@"none"] || stat(l->path.fileSystemRepresentation, &st) || !st.st_size)
        return nil;
    NSMutableDictionary *d = [NSMutableDictionary
        dictionaryWithObjectsAndKeys:@2, @"NSURLSessionResumeInfoVersion",
                                     (l->load.originalRequest.URL ?: q.URL).absoluteString, @"NSURLSessionDownloadURL",
                                     @((long long)st.st_size), @"NSURLSessionResumeBytesReceived", l->path,
                                     @"NSURLSessionResumeInfoLocalPath", nil];
    if (tag) d[@"NSURLSessionResumeEntityTag"] = tag;
    if (date) d[@"NSURLSessionResumeServerDownloadDate"] = date;
    NSString *agent = [q valueForHTTPHeaderField:@"User-Agent"], *from = [q valueForHTTPHeaderField:@"Referer"];
    if (agent) d[@"SOWUserAgent"] = agent;
    if (from) d[@"SOWReferer"] = from;
    NSMutableData *out = [NSMutableData data];
    NSKeyedArchiver *a2 = [[[NSKeyedArchiver alloc] initForWritingWithMutableData:out] autorelease];
    a2.outputFormat = NSPropertyListXMLFormat_v1_0;
    [a2 encodeObject:[NSDictionary dictionaryWithDictionary:d] forKey:root];
    [a2 finishEncoding];
    return out;
}

@implementation SOWDownload

- (void)dealloc {
    if (file >= 0) close(file);
    [load release];
    [path release];
    [super dealloc];
}

- (void)resume {
    [load resume];
}

- (void)suspend {
    [load suspend];
}

- (void)cancel {
    [load cancel];
}

- (void)cancelByProducingResumeData:(void (^)(NSData *))done {
    NSData *d = to_go_on(self);
    [load cancel];
    if (done) done(d);
}

- (NSUInteger)taskIdentifier {
    return load.taskIdentifier;
}

- (NSURLSessionTaskState)state {
    return load.state;
}

- (NSError *)error {
    return load.error;
}

- (NSURLRequest *)originalRequest {
    return load.originalRequest;
}

- (NSURLRequest *)currentRequest {
    return load.currentRequest;
}

- (NSURLResponse *)response {
    return load.response;
}

- (int64_t)countOfBytesReceived {
    return before + load.countOfBytesReceived;
}

- (int64_t)countOfBytesExpectedToReceive {
    int64_t n = load.countOfBytesExpectedToReceive;
    return n < 0 ? n : before + n;
}

- (id)_settings {
    return [load performSelector:_cmd];
}

- (id)_incompleteTaskMetrics {
    return [load performSelector:_cmd];
}

@end

static char key;
static void (*old_disposition)(id, SEL, NSInteger), (*old_data)(id, SEL, NSData *), (*old_finish)(id, SEL, NSError *),
    (*old_response)(id, SEL, NSURLResponse *);
static id (*old_delegate)(id, SEL, NSURLSessionTask *, SEL), (*old_start)(id, SEL, NSURLRequest *, id),
    (*old_go_on)(id, SEL, NSData *, id);

static void tell(NSURLSessionTask *load, SEL what, void (^say)(id delegate, NSURLSession *session)) {
    id session = [load valueForKey:@"session"], to = [session _delegateForTask:load respondingTo:what];
    if (to) [session _addDelegateBlock:^{ say(to, session); }];
}

static void disposition(NSURLSessionTask *self, SEL s, NSInteger d) {
    if (d != NSURLSessionResponseBecomeDownload || objc_getAssociatedObject(self, &key))
        return old_disposition(self, s, d);
    SOWDownload *l = [SOWDownload alloc];
    l->load = [self retain];
    l->path = [[self _pathToDownloadTaskFile] copy];
    if (!l->path) {
        l->path = [[NSTemporaryDirectory()
            stringByAppendingPathComponent:[[NSProcessInfo processInfo] globallyUniqueString]] copy];
    }
    l->file = open(l->path.fileSystemRepresentation, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0644);
    objc_setAssociatedObject(self, &key, l, OBJC_ASSOCIATION_RETAIN);
    [l release];
    tell(self, @selector(URLSession:dataTask:didBecomeDownloadTask:),
         ^(id to, id session) { [to URLSession:session dataTask:(id)self didBecomeDownloadTask:l]; });
    if (l->file < 0) return [self _finishWithError:[self _errorWithCode:NSURLErrorCannotCreateFile description:nil]];
    old_disposition(self, s, NSURLSessionResponseAllow);
}

static void data(NSURLSessionTask *self, SEL s, NSData *d) {
    SOWDownload *l = objc_getAssociatedObject(self, &key);
    if (!l) return old_data(self, s, d);
    const char *p = d.bytes;
    size_t left = d.length;
    while (left) {
        ssize_t n = write(l->file, p, left);
        if (n <= 0) return [self _finishWithError:[self _errorWithCode:NSURLErrorCannotWriteToFile description:nil]];
        p += n;
        left -= n;
    }
    int64_t now = self.countOfBytesReceived + d.length, all = self.countOfBytesExpectedToReceive;
    [self setValue:@(now) forKey:@"countOfBytesReceived"];
    now += l->before;
    if (all >= 0) all += l->before;
    int64_t new = now - l->told;
    if (now != all && CFAbsoluteTimeGetCurrent() - l->toldAt < 0.1) return;
    l->told = now;
    l->toldAt = CFAbsoluteTimeGetCurrent();
    tell(self, @selector(URLSession:downloadTask:didWriteData:totalBytesWritten:totalBytesExpectedToWrite:),
         ^(id to, id session) {
             // For the progress in the Finder
             [l willChangeValueForKey:@"countOfBytesReceived"];
             [l didChangeValueForKey:@"countOfBytesReceived"];
             [to URLSession:session
                              downloadTask:l
                              didWriteData:new
                         totalBytesWritten:now
                 totalBytesExpectedToWrite:all];
         });
}

static void finish(NSURLSessionTask *self, SEL s, NSError *e) {
    SOWDownload *l = [[objc_getAssociatedObject(self, &key) retain] autorelease];
    if (l && !e) {
        tell(self, @selector(URLSession:downloadTask:didFinishDownloadingToURL:), ^(id to, id session) {
            [to URLSession:session downloadTask:l didFinishDownloadingToURL:[NSURL fileURLWithPath:l->path]];
        });
    }
    NSData *more = l && e && e.code != NSURLErrorCancelled ? to_go_on(l) : nil;
    if (more) {
        NSMutableDictionary *i = [NSMutableDictionary dictionaryWithDictionary:e.userInfo];
        i[@"NSURLSessionDownloadTaskResumeData"] = more;
        e = [NSError errorWithDomain:e.domain code:e.code userInfo:i];
    }
    old_finish(self, s, e);
    objc_setAssociatedObject(self, &key, nil, OBJC_ASSOCIATION_RETAIN);
}

// Downloads without a page load before them. Their transfer is a load too, but its delegate only hears of the
// download.
static id delegate(id self, SEL s, NSURLSessionTask *t, SEL what) {
    SOWDownload *l = objc_getAssociatedObject(t, &key);
    if (l && l->own && !strncmp(sel_getName(what), "URLSession:dataTask:", 20)) return nil;
    return old_delegate(self, s, t, what);
}

static void response(NSURLSessionTask *self, SEL s, NSURLResponse *a) {
    SOWDownload *l = objc_getAssociatedObject(self, &key);
    if (!l || !l->own) return old_response(self, s, a);
    NSInteger status = [a isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)a statusCode] : 200;
    if (status != 206) l->before = l->told = 0;
    if (!l->path) {
        l->path = [[self _pathToDownloadTaskFile] copy]
                      ?: [[NSTemporaryDirectory()
                             stringByAppendingPathComponent:[[NSProcessInfo processInfo] globallyUniqueString]] copy];
    }
    old_response(self, s, a);
    // What there is of the file stays
    if (l->waits && status >= 400)
        return [self _finishWithError:[self _errorWithCode:NSURLErrorBadServerResponse description:nil]];
    l->file = open(l->path.fileSystemRepresentation, O_CREAT | O_WRONLY | O_CLOEXEC, 0644);
    if (l->file < 0 || ftruncate(l->file, l->before) || lseek(l->file, l->before, SEEK_SET) < 0)
        [self _finishWithError:[self _errorWithCode:NSURLErrorCannotCreateFile description:nil]];
}

static SOWDownload *own(NSURLSession *session, NSURLRequest *q) {
    NSURLSessionTask *load = [session dataTaskWithRequest:q];
    SOWDownload *l = [SOWDownload alloc];
    l->load = [load retain];
    l->file = -1;
    l->own = YES;
    objc_setAssociatedObject(load, &key, l, OBJC_ASSOCIATION_RETAIN);
    return [l autorelease];
}

static id start(NSURLSession *self, SEL s, NSURLRequest *q, id done) {
    return done || !q ? old_start(self, s, q, done) : own(self, q);
}

static id go_on(NSURLSession *self, SEL s, NSData *data, id done) {
    NSDictionary *all = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil]
                             : nil,
                 *d = all;
    if (![all isKindOfClass:NSDictionary.class]) all = d = nil;
    if (all[@"$archiver"]) {
        NSKeyedUnarchiver *in = [[[NSKeyedUnarchiver alloc] initForReadingWithData:data] autorelease];
        d = [in decodeObjectForKey:root];
        [in finishDecoding];
    }
    // WebKit says where the file is now
    NSString *u = [d isKindOfClass:NSDictionary.class] ? d[@"NSURLSessionDownloadURL"] : nil,
             *path = u ? all[@"NSURLSessionResumeInfoLocalPath"] ?: d[@"NSURLSessionResumeInfoLocalPath"] : nil;
    if (done || !u) return done ? old_go_on(self, s, data, done) : nil;
    NSMutableURLRequest *q = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:u]];
    struct stat st;
    int64_t have = path && !stat(path.fileSystemRepresentation, &st) ? st.st_size : 0;
    NSString *same = d[@"NSURLSessionResumeEntityTag"] ?: d[@"NSURLSessionResumeServerDownloadDate"];
    if (d[@"SOWUserAgent"]) [q setValue:d[@"SOWUserAgent"] forHTTPHeaderField:@"User-Agent"];
    if (d[@"SOWReferer"]) [q setValue:d[@"SOWReferer"] forHTTPHeaderField:@"Referer"];
    // If it's another file now, all of it comes
    if (have && same) {
        [q setValue:[NSString stringWithFormat:@"bytes=%lld-", have] forHTTPHeaderField:@"Range"];
        [q setValue:same forHTTPHeaderField:@"If-Range"];
    } else {
        have = 0;
    }
    SOWDownload *l = own(self, q);
    l->path = [path copy];
    l->before = l->told = have;
    l->waits = YES;
    return l;
}

// Safari saves where a download is as "~/Downloads/...", and gives that to NSURL as it is.
static id (*old_file)(Class, SEL, NSString *), (*old_fileDir)(Class, SEL, NSString *, BOOL),
    (*old_initFile)(id, SEL, NSString *), (*old_initFileDir)(id, SEL, NSString *, BOOL);

static NSString *full(NSString *p) { return [p hasPrefix:@"~/"] ? p.stringByExpandingTildeInPath : p; }

static id file(Class self, SEL s, NSString *p) { return old_file(self, s, full(p)); }

static id fileDir(Class self, SEL s, NSString *p, BOOL d) { return old_fileDir(self, s, full(p), d); }

static id initFile(id self, SEL s, NSString *p) { return old_initFile(self, s, full(p)); }

static id initFileDir(id self, SEL s, NSString *p, BOOL d) { return old_initFileDir(self, s, full(p), d); }

__attribute__((constructor)) static void install(void) {
    Class u = object_getClass(NSURL.class);
    old_file = (void *)method_setImplementation(class_getInstanceMethod(u, @selector(fileURLWithPath:)), (IMP)file);
    old_fileDir = (void *)method_setImplementation(class_getInstanceMethod(u, @selector(fileURLWithPath:isDirectory:)),
                                                   (IMP)fileDir);
    REPLACE("NSURL", "initFileURLWithPath:", initFile);
    REPLACE("NSURL", "initFileURLWithPath:isDirectory:", initFileDir);
    REPLACE("__NSCFURLSessionDataTask", "_applyDisposition:", disposition);
    REPLACE("__NSCFURLSessionDataTask", "_deliverData:", data);
    REPLACE("__NSCFURLSessionDataTask", "_finishWithError:", finish);
    REPLACE("__NSCFURLSessionDataTask", "_deliverResponse:", response);
    REPLACE("__NSCFURLSession", "_delegateForTask:respondingTo:", delegate);
    REPLACE("__NSCFURLSession", "downloadTaskWithRequest:completionHandler:", start);
    REPLACE("__NSCFURLSession", "downloadTaskWithResumeData:completionHandler:", go_on);
}
