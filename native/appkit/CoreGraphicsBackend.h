// What the parts of the CoreGraphics backend share: CoreGraphics.m (the connection), Clipboard.m,
// CoreGraphicsWindow.m (windows and what is shown in them).
#pragma once
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreGraphics/CoreGraphicsPrivate.h>
#import <CoreGraphics/CGSConnection.h>
#import <CoreGraphics/CGSWindow.h>
#import <CoreGraphics/CGSScreen.h>
#import <CoreGraphics/CGSSurface.h>
#include <stdatomic.h>
#import <CoreGraphics/CGSCursorPrivate.h>
#import <CoreGraphics/CGSKeyboardLayout.h>
#import <CoreGraphics/CGSNativeConnection.h>
#import <CoreGraphics/CGSSelection.h>
#import <CoreGraphics/CGWindowPrivate.h>
#include <CarbonCore/UnicodeUtilities.h>
#include "DarlingUnicodeKeyLayout.h"
#include "DarlingUnicodeKeyLayoutCompose.h"
#include "win.h"

@interface WindowsWindowCG : CGSWindow {
@public
    uint64_t _handle;
}
- (void)event:(const struct win_event *)e;
@end

@interface WindowsConnection : CGSConnection <CGSCursorNativeOwner> {
@public
    CGEventSourceRef _source;
    uint64_t _flags;
    CGSKeyboardLayout *_layout;
    uint8_t _keys[32];
    double _restX, _restY;
    CGPoint _last;
    NSMutableDictionary *_byHandle;
    CFSocketRef _socket;
    BOOL _resting;
}
- (CGFloat)mainHeight;
@end

// ---- the clipboard ----
// Text, HTML (formatted text and links) and pictures. The general pasteboard of Darling's CoreFoundation is kept in
// step with it (_CGSHostClipboardStart).
@interface WindowsClipboard : NSObject <CGSSelectionEndpoint> {
    id<CGSSelectionSource> _source;
    int64_t _seen, _own;
    void (^_changed)(void);
}
@property (assign) id<CGSSelectionSource> source;
- (void)check;
@end

#pragma GCC visibility push(hidden)

// CoreGraphics.m
CGRect rect(struct win_rect r);

#pragma GCC visibility pop
