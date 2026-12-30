// Dock tile plug-in for the calendar app: today's date and the unanswered-invites badge,
// even while the app is closed (the same mechanism Apple's Calendar uses).
// Built by build.sh into <Calendar app>.app/Contents/PlugIns/DateTile.docktileplugin.
#import <Cocoa/Cocoa.h>

// Exposed (not static) so the date layout can be rendered and checked outside the Dock.
NSImage *HGDateTileImage(NSImage *blank, NSDate *date, NSLocale *locale, NSString *style);

@interface HGDateTilePlugIn : NSObject <NSDockTilePlugIn>
@property (strong) NSDockTile *tile;
@property (strong) id dayObserver;
@property (strong) NSTimer *timer;
@end

@implementation HGDateTilePlugIn

- (void)setDockTile:(NSDockTile *)dockTile {
    [self.timer invalidate];
    self.timer = nil;
    if (self.dayObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:self.dayObserver];
        self.dayObserver = nil;
    }
    self.tile = dockTile;
    if (!dockTile) return;

    NSImageView *view = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, dockTile.size.width, dockTile.size.height)];
    view.imageScaling = NSImageScaleProportionallyUpOrDown;
    dockTile.contentView = view;

    __weak typeof(self) weakSelf = self;
    self.dayObserver = [[NSNotificationCenter defaultCenter] addObserverForName:NSCalendarDayChangedNotification
                                                                         object:nil queue:[NSOperationQueue mainQueue]
                                                                     usingBlock:^(NSNotification *n) { [weakSelf refresh]; }];
    // Also catches the badge changing and missed day-change notifications after sleep.
    self.timer = [NSTimer scheduledTimerWithTimeInterval:300 repeats:YES block:^(NSTimer *t) { [weakSelf refresh]; }];
    [self refresh];
}

static void drawCentered(NSString *s, NSFont *font, NSColor *color, CGFloat kern, NSPoint center) {
    NSDictionary *a = @{ NSFontAttributeName: font, NSForegroundColorAttributeName: color, NSKernAttributeName: @(kern) };
    NSAttributedString *str = [[NSAttributedString alloc] initWithString:s attributes:a];
    CGFloat w = str.size.width - kern;
    CGFloat baseline = center.y - font.capHeight / 2;
    [str drawAtPoint:NSMakePoint(center.x - w / 2, baseline + font.descender)];
}

// Draws a one-line label centered on `center` (by cap height, like drawCentered), shrinking it (font and
// tracking together) when it is wider than maxWidth, and keeping its ink between `low` and `high`:
// weekday and month names in some scripts (Khmer, Burmese) stack far above or below Latin capitals.
static NSAttributedString *labelLine(NSString *s, CGFloat size, NSFontWeight weight, NSColor *color, CGFloat kern,
                                     NSFont **font, CGFloat *width, CGRect *ink) {
    *font = [NSFont systemFontOfSize:size weight:weight];
    NSAttributedString *a = [[NSAttributedString alloc] initWithString:s attributes:@{
        NSFontAttributeName: *font, NSForegroundColorAttributeName: color, NSKernAttributeName: @(kern) }];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)a);
    *ink = CTLineGetBoundsWithOptions(line, kCTLineBoundsUseGlyphPathBounds);   // relative to the baseline
    CFRelease(line);
    *width = a.size.width - kern;
    return a;
}

static void drawLabel(NSString *s, CGFloat size, NSFontWeight weight, NSColor *color, CGFloat kern,
                      NSPoint center, CGFloat maxWidth, CGFloat low, CGFloat high) {
    NSFont *font; CGFloat width; CGRect ink;
    CGFloat scale = 1;
    NSAttributedString *a = labelLine(s, size, weight, color, kern, &font, &width, &ink);
    if (width > maxWidth) {
        scale = maxWidth / width;
        a = labelLine(s, size * scale, weight, color, kern * scale, &font, &width, &ink);
    }
    CGFloat baseline = center.y - font.capHeight / 2;
    if (ink.size.height > high - low) {
        scale *= (high - low) / ink.size.height;
        a = labelLine(s, size * scale, weight, color, kern * scale, &font, &width, &ink);
        baseline = (low + high) / 2 - CGRectGetMidY(ink);
    } else if (baseline + CGRectGetMinY(ink) < low) {
        baseline = low - CGRectGetMinY(ink);
    } else if (baseline + CGRectGetMaxY(ink) > high) {
        baseline = high - CGRectGetMaxY(ink);
    }
    [a drawAtPoint:NSMakePoint(center.x - width / 2, baseline + font.descender)];
}

// Abbreviated stand-alone weekday or month in the user's language, uppercased, trailing dots dropped.
static NSString *dateLabel(NSDate *date, NSLocale *locale, NSString *format) {
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.locale = locale;
    f.calendar = [NSCalendar currentCalendar];   // the same calendar as the day number
    f.dateFormat = format;
    NSString *s = [[f stringFromDate:date] uppercaseStringWithLocale:locale];
    while ([s hasSuffix:@"."]) s = [s substringToIndex:s.length - 1];
    return s;
}

// The month's color: the dark shade of the icon's header, as in IconArt.calendarPalettes.
static NSColor *accentFor(NSString *style) {
    if ([style isEqualToString:@"dayroom"]) return [NSColor colorWithSRGBRed:0xC2/255.0 green:0x41/255.0 blue:0x0C/255.0 alpha:1];
    return [NSColor colorWithSRGBRed:0x18/255.0 green:0x5A/255.0 blue:0xBC/255.0 alpha:1];
}

// The dated icon: weekday in the band, the day large, the month small under it.
// Same 1024pt layout, sizes and colors as IconArt.calendar(date:) in the app: change both together.
NSImage *HGDateTileImage(NSImage *blank, NSDate *date, NSLocale *locale, NSString *style) {
    NSString *weekday = dateLabel(date, locale, @"ccc");
    NSString *month = dateLabel(date, locale, @"LLL");
    NSString *day = [NSString stringWithFormat:@"%ld", (long)[[NSCalendar currentCalendar] component:NSCalendarUnitDay fromDate:date]];
    NSColor *ink = [NSColor colorWithSRGBRed:0x3C/255.0 green:0x40/255.0 blue:0x43/255.0 alpha:1];
    NSColor *accent = accentFor(style);
    return [NSImage imageWithSize:NSMakeSize(1024, 1024) flipped:NO drawingHandler:^BOOL(NSRect r) {
        [blank drawInRect:r];
        CGFloat headerBottom = 924 - 214;
        drawLabel(weekday, 112, NSFontWeightBold, [NSColor whiteColor], 5, NSMakePoint(512, headerBottom + 80), 520,
                  headerBottom + 18, 924 - 56);
        drawCentered(day, [NSFont systemFontOfSize:360 weight:NSFontWeightMedium], ink, -10, NSMakePoint(512, 458));
        drawLabel(month, 80, NSFontWeightSemibold, accent, 6, NSMakePoint(512, 224), 560, 100 + 36, 306);
        return YES;
    }];
}

- (void)refresh {
    NSDockTile *tile = self.tile;
    if (!tile) return;
    NSBundle *bundle = [NSBundle bundleForClass:[self class]];
    NSImage *blank = [[NSImage alloc] initWithContentsOfURL:[bundle URLForResource:@"blank" withExtension:@"png"]];
    ((NSImageView *)tile.contentView).image =
        HGDateTileImage(blank, [NSDate date], [NSLocale autoupdatingCurrentLocale], [bundle objectForInfoDictionaryKey:@"HGIcon"]);

    // Unanswered invites, written by the app into the suite it shares with Mailroom.
    NSString *suite = [bundle objectForInfoDictionaryKey:@"HGSharedSuite"];
    NSInteger pending = 0;
    if (suite.length) {
        CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("pendingInvites"), (__bridge CFStringRef)suite);
        if (v) {
            if (CFGetTypeID(v) == CFNumberGetTypeID()) pending = [(__bridge NSNumber *)v integerValue];
            CFRelease(v);
        }
    }
    tile.badgeLabel = pending > 0 ? [NSString stringWithFormat:@"%ld", (long)pending] : nil;
    [tile display];
}

@end
