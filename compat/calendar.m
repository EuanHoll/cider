// The calendar of a date field. Darling's NSDatePicker only has the kind with numbers and drew that where a month
// should be.
#import "sow.h"
#import <objc/runtime.h>

static char monthKey;

static BOOL isCalendar(NSDatePicker *p) { return p.datePickerStyle == 1 && (p.datePickerElements & 0xc0) == 0xc0; }

static NSCalendar *calendarOf(NSDatePicker *p) {
    NSCalendar *c = [[(p.calendar ?: [NSCalendar currentCalendar]) copy] autorelease];
    if (p.timeZone) c.timeZone = p.timeZone;
    if (p.locale) c.locale = p.locale;
    return c;
}

// Its first day, noon
static NSDate *monthOf(NSDatePicker *p) {
    NSCalendar *c = calendarOf(p);
    NSDateComponents *d = [c components:NSCalendarUnitYear | NSCalendarUnitMonth fromDate:objc_getAssociatedObject(p, &monthKey) ?: p.dateValue ?: [NSDate date]];
    d.day = 1;
    d.hour = 12;
    return [c dateFromComponents:d];
}

static void turn(NSDatePicker *p, NSInteger months) {
    NSDate *d = nil;
    if (months) {
        NSDateComponents *a = [[NSDateComponents new] autorelease];
        a.month = months;
        d = [calendarOf(p) dateByAddingComponents:a toDate:monthOf(p) options:0];
    }
    objc_setAssociatedObject(p, &monthKey, d, OBJC_ASSOCIATION_RETAIN);
    [p setNeedsDisplay:YES];
}

// everything counts from the top left; h: two lines of heading and six weeks
static NSRect cell(NSDatePicker *p, int row, int column) {
    NSRect b = p.bounds;
    CGFloat w = b.size.width / 7, h = b.size.height / 8, y = row * h;
    return NSMakeRect(NSMinX(b) + column * w, p.isFlipped ? NSMinY(b) + y : NSMaxY(b) - y - h, w, h);
}

static NSDate *dayAt(NSDatePicker *p, int index, BOOL *inside) {
    NSCalendar *c = calendarOf(p);
    NSDate *first = monthOf(p);
    int lead = ([c component:NSCalendarUnitWeekday fromDate:first] - c.firstWeekday + 7) % 7;
    NSDateComponents *a = [[NSDateComponents new] autorelease];
    a.day = index - lead;
    NSDate *d = [c dateByAddingComponents:a toDate:first options:0];
    if (inside)
        *inside = [c component:NSCalendarUnitMonth fromDate:d] == [c component:NSCalendarUnitMonth fromDate:first];
    return d;
}

// That day, at the time that the field already has
static NSDate *withTime(NSDatePicker *p, NSDate *day) {
    NSCalendar *c = calendarOf(p);
    NSDateComponents *t = [c components:NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond
                               fromDate:p.dateValue ?: day],
                     *d = [c components:NSCalendarUnitEra | NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay
                               fromDate:day];
    d.hour = t.hour;
    d.minute = t.minute;
    d.second = t.second;
    return [c dateFromComponents:d];
}

static BOOL allowed(NSDatePicker *p, NSDate *day) {
    NSDate *d = withTime(p, day);
    NSCalendar *c = calendarOf(p);
    return !(p.minDate && [c compareDate:d toDate:p.minDate toUnitGranularity:NSCalendarUnitDay] < 0) &&
           !(p.maxDate && [c compareDate:d toDate:p.maxDate toUnitGranularity:NSCalendarUnitDay] > 0);
}

static void text(NSString *s, NSRect r, NSFont *f, NSColor *k, BOOL left) {
    NSDictionary *a = @{NSFontAttributeName : f, NSForegroundColorAttributeName : k};
    NSSize z = [s sizeWithAttributes:a];
    [s drawAtPoint:NSMakePoint(left ? NSMinX(r) + 5 : NSMidX(r) - z.width / 2, NSMidY(r) - z.height / 2)
        withAttributes:a];
}

static void (*old_draw)(id, SEL, NSRect);

static void draw(NSDatePicker *p, SEL s, NSRect dirty) {
    if (!isCalendar(p)) return old_draw(p, s, dirty);
    NSCalendar *c = calendarOf(p);
    [[NSColor controlBackgroundColor] set];
    NSRectFill(p.bounds);
    CGFloat size = MAX(9, MIN(13, p.bounds.size.height / 8 * .6));
    NSFont *f = [NSFont systemFontOfSize:size], *bold = [NSFont boldSystemFontOfSize:size];
    NSColor *ink = [NSColor textColor], *pale = [NSColor tertiaryLabelColor] ?: [NSColor grayColor];
    NSDateFormatter *name = [[NSDateFormatter new] autorelease];
    name.calendar = c;
    name.timeZone = c.timeZone;
    name.locale = p.locale ?: [NSLocale currentLocale];
    name.dateFormat = @"LLL yyyy";
    text([name stringFromDate:monthOf(p)], cell(p, 0, 0), bold, ink, YES);
    text(@"‹", cell(p, 0, 4), bold, ink, NO);
    text(@"•", cell(p, 0, 5), bold, ink, NO);
    text(@"›", cell(p, 0, 6), bold, ink, NO);
    NSArray *names = name.veryShortStandaloneWeekdaySymbols ?: name.veryShortWeekdaySymbols;
    for (int i = 0; i < 7 && names.count == 7; i++)
        text(names[(i + c.firstWeekday - 1) % 7], cell(p, 1, i), f, [NSColor secondaryLabelColor] ?: pale, NO);
    for (int i = 0; i < 42; i++) {
        BOOL in;
        NSDate *d = dayAt(p, i, &in);
        NSRect r = cell(p, 2 + i / 7, i % 7);
        BOOL chosen = p.dateValue && [c isDate:d inSameDayAsDate:p.dateValue], today = [c isDate:d
                                                                                   inSameDayAsDate:[NSDate date]];
        if (chosen) {
            [[NSColor selectedContentBackgroundColor] set];
            [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 1, 1) xRadius:4 yRadius:4] fill];
        }
        text([NSString stringWithFormat:@"%ld", (long)[c component:NSCalendarUnitDay fromDate:d]], r, today ? bold : f,
             chosen                  ? [NSColor whiteColor]
             : !in || !allowed(p, d) ? pale
             : today                 ? [NSColor systemBlueColor]
                                     : ink,
             NO);
    }
}

static void (*old_down)(id, SEL, NSEvent *);

static void down(NSDatePicker *p, SEL s, NSEvent *e) {
    if (!isCalendar(p)) return old_down(p, s, e);
    if (!p.isEnabled) return;
    NSPoint q = [p convertPoint:e.locationInWindow fromView:nil];
    for (int row = 0; row < 8; row++) {
        for (int x = 0; x < 7; x++) {
            if (NSPointInRect(q, cell(p, row, x))) {
                if (row == 0) {
                    if (x == 4) {
                        turn(p, -1);
                    } else if (x == 6) {
                        turn(p, 1);
                    } else if (x == 5) {
                        objc_setAssociatedObject(p, &monthKey, [NSDate date], OBJC_ASSOCIATION_RETAIN);
                        [p setNeedsDisplay:YES];
                    }
                    return;
                }
                if (row == 1) return;
                NSDate *d = dayAt(p, (row - 2) * 7 + x, NULL);
                if (!allowed(p, d)) return;
                p.dateValue = withTime(p, d);
                turn(p, 0);
                [p sendAction:p.action to:p.target];
                return;
            }
        }
    }
}

__attribute__((constructor)) static void SOWInstallCalendar(void) {
    Class c = objc_getClass("NSDatePicker");
    if (!c) return;
    Method m = class_getInstanceMethod(c, @selector(drawRect:));
    old_draw = (void *)method_getImplementation(m);
    class_replaceMethod(c, @selector(drawRect:), (IMP)draw, method_getTypeEncoding(m));
    m = class_getInstanceMethod(c, @selector(mouseDown:));
    old_down = (void *)method_getImplementation(m);
    class_replaceMethod(c, @selector(mouseDown:), (IMP)down, method_getTypeEncoding(m));
}
