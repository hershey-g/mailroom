// Dock tile plug-in for the calendar app: today's date and the unanswered-invites badge,
// even while the app is closed (the same mechanism Apple's Calendar uses).
// Built by build.sh into <Calendar app>.app/Contents/PlugIns/DateTile.docktileplugin.
#import <Cocoa/Cocoa.h>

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

- (void)refresh {
    NSDockTile *tile = self.tile;
    if (!tile) return;
    NSBundle *bundle = [NSBundle bundleForClass:[self class]];
    NSImage *base = [[NSImage alloc] initWithContentsOfURL:[bundle URLForResource:@"blank" withExtension:@"png"]];
    NSDate *now = [NSDate date];
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"MMM";
    NSString *month = [[f stringFromDate:now] uppercaseString];
    NSString *day = [NSString stringWithFormat:@"%ld", (long)[[NSCalendar currentCalendar] component:NSCalendarUnitDay fromDate:now]];
    NSColor *ink = [NSColor colorWithSRGBRed:0x3C/255.0 green:0x40/255.0 blue:0x43/255.0 alpha:1];

    // Same 1024pt layout as IconArt.calendar(date:) in the app.
    NSImage *img = [NSImage imageWithSize:NSMakeSize(1024, 1024) flipped:NO drawingHandler:^BOOL(NSRect r) {
        [base drawInRect:r];
        CGFloat headerBottom = 924 - 214;
        drawCentered(month, [NSFont systemFontOfSize:104 weight:NSFontWeightBold], [NSColor whiteColor], 10,
                     NSMakePoint(512, headerBottom + 92));
        drawCentered(day, [NSFont systemFontOfSize:400 weight:NSFontWeightMedium], ink, -8,
                     NSMakePoint(512, (100 + headerBottom) / 2 - 6));
        return YES;
    }];
    ((NSImageView *)tile.contentView).image = img;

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
