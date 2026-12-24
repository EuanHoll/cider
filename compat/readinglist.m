// Safari's reading list.
#import <objc/message.h>
#import "sow.h"

// The reading list: when a page has been fetched Safari first says so and then notes the result. What watches it
// hears of it at once here, finds no result yet and fetches the page again, for ever, and the bookmarks file, which
// waits for the changes to end, was never written.
static BOOL (*old_needsInfo)(id, SEL);

static BOOL needsInfo(id self, SEL s) {
    if (!old_needsInfo(self, s)) return NO;
    NSDate *last = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("dateLastFetched"));
    if (![last isKindOfClass:[NSDate class]]) return YES;
    NSTimeInterval ago = -last.timeIntervalSinceNow;
    return ago < 0 || ago > 60;
}

__attribute__((constructor)) static void installReading(void) {
    REPLACE("ReadingListItem", "needsInfoUpdated", needsInfo);
}
