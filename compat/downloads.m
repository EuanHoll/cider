// Downloads. WebKit first loads a page, and asks for the load to go on as a download once it sees that it can't show it. Darling's
// network session can't do that and gave an error instead. Here the same transfer goes on, into the file that WebKit has chosen.
#import "sow.h"
#include <fcntl.h>
#include <unistd.h>
#define REPLACE(cls, sel, imp) do { Method m = class_getInstanceMethod(objc_getClass(cls), sel_registerName(sel)); if (m) *(IMP *)&old_##imp = method_setImplementation(m, (IMP)imp); } while (0)

@interface NSURLSessionTask (SOWDownloads)
- (NSString *)_pathToDownloadTaskFile;
- (void)_finishWithError:(NSError *)e;
- (NSError *)_errorWithCode:(NSInteger)code description:(NSString *)text;
- (id)_delegateForTask:(NSURLSessionTask *)t respondingTo:(SEL)s;  // of the session
- (void)_addDelegateBlock:(void (^)(void))b;
@end

// Stands for the page load from then on, under the same number.
@interface SOWDownload : NSURLSessionDownloadTask { @public NSURLSessionTask *load; NSString *path; int file; int64_t told; CFAbsoluteTime toldAt; } @end
@implementation SOWDownload
- (void)dealloc { if (file >= 0) close(file); [load release]; [path release]; [super dealloc]; }
- (void)resume { [load resume]; }
- (void)suspend { [load suspend]; }
- (void)cancel { [load cancel]; }
- (void)cancelByProducingResumeData:(void (^)(NSData *))done { [load cancel]; if (done) done(nil); }
- (NSUInteger)taskIdentifier { return load.taskIdentifier; }
- (NSURLSessionTaskState)state { return load.state; }
- (NSError *)error { return load.error; }
- (NSURLRequest *)originalRequest { return load.originalRequest; }
- (NSURLRequest *)currentRequest { return load.currentRequest; }
- (NSURLResponse *)response { return load.response; }
- (int64_t)countOfBytesReceived { return load.countOfBytesReceived; }
- (int64_t)countOfBytesExpectedToReceive { return load.countOfBytesExpectedToReceive; }
- (id)_settings { return [load performSelector:_cmd]; }
- (id)_incompleteTaskMetrics { return [load performSelector:_cmd]; }
@end

static char key;
static void (*old_disposition)(id, SEL, NSInteger), (*old_data)(id, SEL, NSData *), (*old_finish)(id, SEL, NSError *);
static void tell(NSURLSessionTask *load, SEL what, void (^say)(id delegate, NSURLSession *session)) {
    id session = [load valueForKey:@"session"], to = [session _delegateForTask:load respondingTo:what]; if (to) [session _addDelegateBlock:^{ say(to, session); }];
}
static void disposition(NSURLSessionTask *self, SEL s, NSInteger d) {
    if (d != NSURLSessionResponseBecomeDownload || objc_getAssociatedObject(self, &key)) return old_disposition(self, s, d);
    SOWDownload *l = [SOWDownload alloc]; l->load = [self retain]; l->path = [[self _pathToDownloadTaskFile] copy];
    if (!l->path) l->path = [[NSTemporaryDirectory() stringByAppendingPathComponent:[[NSProcessInfo processInfo] globallyUniqueString]] copy];
    l->file = open(l->path.fileSystemRepresentation, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0644);
    objc_setAssociatedObject(self, &key, l, OBJC_ASSOCIATION_RETAIN); [l release];
    tell(self, @selector(URLSession:dataTask:didBecomeDownloadTask:), ^(id to, id session) { [to URLSession:session dataTask:(id)self didBecomeDownloadTask:l]; });
    if (l->file < 0) return [self _finishWithError:[self _errorWithCode:NSURLErrorCannotCreateFile description:nil]];
    old_disposition(self, s, NSURLSessionResponseAllow);
}
static void data(NSURLSessionTask *self, SEL s, NSData *d) {
    SOWDownload *l = objc_getAssociatedObject(self, &key); if (!l) return old_data(self, s, d);
    const char *p = d.bytes; size_t left = d.length;
    while (left) { ssize_t n = write(l->file, p, left); if (n <= 0) return [self _finishWithError:[self _errorWithCode:NSURLErrorCannotWriteToFile description:nil]]; p += n; left -= n; }
    int64_t now = self.countOfBytesReceived + d.length, all = self.countOfBytesExpectedToReceive, new = now - l->told; [self setValue:@(now) forKey:@"countOfBytesReceived"];
    if (now != all && CFAbsoluteTimeGetCurrent() - l->toldAt < 0.1) return; l->told = now; l->toldAt = CFAbsoluteTimeGetCurrent();
    tell(self, @selector(URLSession:downloadTask:didWriteData:totalBytesWritten:totalBytesExpectedToWrite:), ^(id to, id session) {
        [l willChangeValueForKey:@"countOfBytesReceived"]; [l didChangeValueForKey:@"countOfBytesReceived"];  // for the progress in the Finder
        [to URLSession:session downloadTask:l didWriteData:new totalBytesWritten:now totalBytesExpectedToWrite:all]; });
}
static void finish(NSURLSessionTask *self, SEL s, NSError *e) {
    SOWDownload *l = [[objc_getAssociatedObject(self, &key) retain] autorelease];
    if (l && !e) tell(self, @selector(URLSession:downloadTask:didFinishDownloadingToURL:), ^(id to, id session) { [to URLSession:session downloadTask:l didFinishDownloadingToURL:[NSURL fileURLWithPath:l->path]]; });
    old_finish(self, s, e); objc_setAssociatedObject(self, &key, nil, OBJC_ASSOCIATION_RETAIN);
}
__attribute__((constructor)) static void install(void) {
    REPLACE("__NSCFURLSessionDataTask", "_applyDisposition:", disposition); REPLACE("__NSCFURLSessionDataTask", "_deliverData:", data); REPLACE("__NSCFURLSessionDataTask", "_finishWithError:", finish);
}
