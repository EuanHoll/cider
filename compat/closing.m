// What Safari does at each change of tabs that nobody has anything from here.
#import "sow.h"

// The people who share a tab group are told which tab is in front, by an agent of iCloud that isn't here: each time a
// connection is prepared, launchd looks for the agent, and Safari stands still until launchd has time to say that
// there is none (up to half a minute when many tabs start their processes).
static void presence(id self, SEL s, id tab) {}

// The tab that goes gives its place to another one, and before that Safari lays it out and takes its picture for the
// tab overview, where it will never be.
static BOOL closing;
static void (*old_close)(id, SEL, id, BOOL), (*old_snapshot)(id, SEL, id, BOOL);

static void closeTab(id self, SEL s, id tab, BOOL undo) {
    BOOL was = closing;
    closing = YES;
    @try {
        old_close(self, s, tab, undo);
    } @finally {
        closing = was;
    }
}

static void snapshot(id self, SEL s, id of, BOOL shown) {
    if (!closing) old_snapshot(self, s, of, shown);
}

// When the overview of the tabs opens, the page in front is pictured the quick way, by the window server, which can't
// do that here: a start page in front had an empty place in it. Then it is drawn. Not at other times (20 to 80 ms for
// each new tab): a page that is no longer in front gets its picture later anyway.
static BOOL overview, drawn;
static void (*old_overview)(id, SEL);
static id (*old_take)(id, SEL, id, BOOL, BOOL);
static BOOL (*old_can)(id, SEL, id);

static void showOverview(id self, SEL s) {
    overview = YES;
    @try {
        old_overview(self, s);
    } @finally {
        overview = NO;
    }
}

static BOOL can(id self, SEL s, id of) { return !drawn && old_can(self, s, of); }

static id take(id self, SEL s, id of, BOOL quick, BOOL shown) {
    id i = old_take(self, s, of, quick, shown);
    if (i || !overview) return i;
    drawn = YES;
    @try {
        return old_take(self, s, of, NO, shown);
    } @finally {
        drawn = NO;
    }
}

// A new tab comes in two halves: its button in the tab bar, and in the main queue's next turn the tab itself with its
// page. In between the whole window was laid out and drawn, which only kept the page waiting.
extern void SOWHoldWindows(BOOL hold); // waiting.m
static void (*old_choose)(id, SEL, id, BOOL, id), (*old_apply)(id, SEL, id, id, id, id);

static void chooseTab(id self, SEL s, id tab, BOOL later, id done) {
    if (later) SOWHoldWindows(YES);
    old_choose(self, s, tab, later, done);
}

static void applyTab(id self, SEL s, id tab, id before, id items, id done) {
    old_apply(self, s, tab, before, items, done);
    SOWHoldWindows(NO);
}

__attribute__((constructor)) static void install(void) {
    if (getenv("SOW_SERVICE")) return;
    Method m = class_getInstanceMethod(objc_getClass("WBTabGroupSyncAgentProxy"),
                                       sel_registerName("movePresenceForParticipantToTabWithUUID:"));
    if (m) method_setImplementation(m, (IMP)presence);
    Method a = class_getInstanceMethod(objc_getClass("BrowserWindowController"),
                                       sel_registerName("_closeTabWithoutConfirming:allowUndo:")),
           b = class_getInstanceMethod(objc_getClass("CustomViewSnapshotCache"),
                                       sel_registerName("takeSnapshotWithProvider:ifHasShownInWindowOnly:"));
    if (a && b) {
        old_close = (void *)method_setImplementation(a, (IMP)closeTab);
        old_snapshot = (void *)method_setImplementation(b, (IMP)snapshot);
    }
    Class c = objc_getClass("CustomViewSnapshotCache");
    a = class_getInstanceMethod(c,
                                sel_registerName("_takeSnapshotWithProvider:requireFastPath:ifHasShownInWindowOnly:"));
    b = class_getInstanceMethod(c, sel_registerName("_providerCanUseFastSnapshotPath:"));
    m = class_getInstanceMethod(objc_getClass("BrowserWindowController"), sel_registerName("setUpVisualTabPickerView"));
    if (a && b && m) {
        old_take = (void *)method_setImplementation(a, (IMP)take);
        old_can = (void *)method_setImplementation(b, (IMP)can);
        old_overview = (void *)method_setImplementation(m, (IMP)showOverview);
    }
    a = class_getInstanceMethod(objc_getClass("BrowserWindowController"),
                                sel_registerName("_selectTab:asynchronously:completionHandler:"));
    b = class_getInstanceMethod(
        objc_getClass("BrowserWindowController"),
        sel_registerName(
            "_applyTabSelectionStateUpdateForTab:previouslySelectedTab:selectedTabViewItems:completionHandler:"));
    if (a && b) {
        old_choose = (void *)method_setImplementation(a, (IMP)chooseTab);
        old_apply = (void *)method_setImplementation(b, (IMP)applyTab);
    }
}
