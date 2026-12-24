// Dragging within Safari: favourites on the start page, bookmarks.
#import "sow.h"

@interface NSPasteboardItem (SOWDragging)
- (NSData *)_storedDataForType:(NSString *)type;
- (id)_promiseOwner;
@end

// Safari's favourites add an old kind of address to the pasteboard while they are asked what they can give. Darling
// then made two items, and the pasteboard itself only told of the first. So Safari did not see which bookmark it was:
// a favourite that was moved was there twice.
static BOOL (*old_write)(NSPasteboard *, SEL, NSArray *);

static BOOL writeObjects(NSPasteboard *self, SEL s, NSArray *objects) {
    BOOL empty = !self.types.count, ok = old_write(self, s, objects);
    NSPasteboardItem *first = empty && ok ? self.pasteboardItems.firstObject : nil;
    NSArray *known = self.types;
    for (NSString *t in first.types) {
        if (![known containsObject:t]) {
            NSData *d = [first _storedDataForType:t];
            if (d)
                [self setData:d forType:t];
            else
                [self addTypes:@[ t ] owner:[first _promiseOwner]];
        }
    }
    return ok;
}

// Where a drag is and ends. Darling's drag within the program tells the place of the pointer, and its session takes
// that for the picture's corner: the place was up to a tile too far to the upper right, and Safari throws a favourite
// away that is let go outside the window. A drag that is given up with Escape ends where it began, as its picture
// goes back there.
static NSPoint began;

static NSPoint corner(id self, NSPoint pointer) {
    NSPoint *in = (NSPoint *)((char *)self + ivar_getOffset(class_getInstanceVariable([self class], "_mouseInImage")));
    return NSMakePoint(pointer.x - in->x, pointer.y - in->y);
}

static void (*old_beganAt)(id, SEL, NSImage *, NSPoint), (*old_movedTo)(id, SEL, NSImage *, NSPoint),
    (*old_endedAt)(id, SEL, NSImage *, NSPoint, NSDragOperation);

static void beganAt(id self, SEL s, NSImage *i, NSPoint p) {
    began = p;
    old_beganAt(self, s, i, p);
}

static void movedTo(id self, SEL s, NSImage *i, NSPoint p) { old_movedTo(self, s, i, corner(self, p)); }

static void endedAt(id self, SEL s, NSImage *i, NSPoint p, NSDragOperation o) {
    NSEvent *e = NSApp.currentEvent;
    BOOL given = !o && e.type == NSEventTypeKeyDown && [e.characters isEqual:@"\033"];
    old_endedAt(self, s, i, given ? began : corner(self, p), o);
}

// Who takes a drag is found by the names of its types. On a Mac by their kinds, and what a promised file will be
// counts too: the rows of the start page's Edit panel promise a file of plain data and take plain data, and could not
// be dropped.
static NSView *(*old_destination)(NSWindow *, SEL, NSPoint, NSArray *);

static NSView *destination(NSWindow *self, SEL s, NSPoint p, NSArray *types) {
    NSMutableArray *all = [NSMutableArray arrayWithArray:types];
    NSString *promised = [types containsObject:@"com.apple.pasteboard.promised-file-content-type"]
                             ? [[NSPasteboard pasteboardWithName:NSPasteboardNameDrag]
                                   stringForType:@"com.apple.pasteboard.promised-file-content-type"]
                             : nil;
    if (promised) [all addObject:promised];
    for (NSView *v = [self.contentView.superview hitTest:[self convertPointFromScreen:p]]; v; v = v.superview) {
        for (NSString *takes in v.registeredDraggedTypes) {
            for (NSString *t in all)
                if ([t isEqual:takes] || UTTypeConformsTo((CFStringRef)t, (CFStringRef)takes)) return v;
        }
    }
    return old_destination(self, s, p, types);
}

__attribute__((constructor)) static void install(void) {
    Method m = class_getInstanceMethod([NSPasteboard class], @selector(writeObjects:));
    old_write = (void *)method_setImplementation(m, (IMP)writeObjects);
    m = class_getInstanceMethod([NSWindow class], sel_registerName("_inProcessDragDestinationAt:types:"));
    if (m) old_destination = (void *)method_setImplementation(m, (IMP)destination);
    Class c = objc_getClass("NSDraggingSession");
    m = class_getInstanceMethod(c, @selector(draggedImage:beganAt:));
    old_beganAt = (void *)method_setImplementation(m, (IMP)beganAt);
    m = class_getInstanceMethod(c, @selector(draggedImage:movedTo:));
    old_movedTo = (void *)method_setImplementation(m, (IMP)movedTo);
    m = class_getInstanceMethod(c, @selector(draggedImage:endedAt:operation:));
    old_endedAt = (void *)method_setImplementation(m, (IMP)endedAt);
}
