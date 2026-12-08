// Dedicated native test windows. All commands act only on these two NSWindows.
#import "backend.h"
#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>
#import <stdio.h>
#import "showcase.h"

@interface RdFixtureInput : NSObject
@property(nonatomic) NSInteger clicks;
- (void)bump:(id)sender;
@end
@implementation RdFixtureInput
- (void)bump:(id)sender {
    self.clicks += 1;
}
@end

static NSPanel *selfPanel;
static NSTextField *inputField;
static NSTextField *coverField;
static NSButton *inputButton;
static RdFixtureInput *inputCounter;

// backend.m maps nx/ny onto the CG window bounds as origin + n * (size - 1).
static void normalizedCenter(NSWindow *window, NSView *view, double *nx, double *ny) {
    NSRect onScreen = [window convertRectToScreen:[view convertRect:view.bounds toView:nil]];
    CGFloat primaryMaxY = NSMaxY(NSScreen.screens.firstObject.frame);
    CGFloat windowTop = primaryMaxY - NSMaxY(window.frame);
    CGFloat width = NSWidth(window.frame), height = NSHeight(window.frame);
    CGFloat centerX = NSMidX(onScreen), centerY = primaryMaxY - NSMidY(onScreen);
    *nx = width > 1 ? (centerX - NSMinX(window.frame)) / (width - 1) : 0;
    *ny = height > 1 ? (centerY - windowTop) / (height - 1) : 0;
}

// backend.m maps nx/ny onto the CG window bounds as origin + n * (size - 1).
static void normalizedWindowPoint(NSWindow *window, NSPoint inWindow, double *nx, double *ny) {
    NSRect onScreen = [window convertRectToScreen:NSMakeRect(inWindow.x, inWindow.y, 1, 1)];
    CGFloat primaryMaxY = NSMaxY(NSScreen.screens.firstObject.frame);
    CGFloat windowTop = primaryMaxY - NSMaxY(window.frame);
    CGFloat width = NSWidth(window.frame), height = NSHeight(window.frame);
    CGFloat px = NSMidX(onScreen), py = primaryMaxY - NSMidY(onScreen);
    *nx = width > 1 ? (px - NSMinX(window.frame)) / (width - 1) : 0;
    *ny = height > 1 ? (py - windowTop) / (height - 1) : 0;
}

static NSWindow *coloredWindow(NSString *title, NSColor *color, NSRect rect) {
    NSUInteger mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                      NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
    NSWindow *w = [[NSWindow alloc] initWithContentRect:rect
                                              styleMask:mask
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    w.releasedWhenClosed = NO;
    w.animationBehavior = NSWindowAnimationBehaviorNone;
    w.title = title;
    w.backgroundColor = color;
    w.opaque = YES;
    return w;
}

// AppKit owns the model frame. WindowServer may temporarily publish a different
// presentation frame during ordering; never use that transitional frame as the oracle.
static NSDictionary *globalBounds(NSWindow *window) {
    NSRect frame = window.frame;
    NSRect primary = NSScreen.screens.firstObject.frame;
    return @{
        @"x" : @(llround(NSMinX(frame))),
        @"y" : @(llround(NSMaxY(primary) - NSMaxY(frame))),
        @"w" : @(llround(NSWidth(frame))),
        @"h" : @(llround(NSHeight(frame))),
    };
}

int main(int argc, char **argv) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        BOOL inputMode = argc==2 && !strcmp(argv[1], "--input");
        [NSApp setActivationPolicy:inputMode ? NSApplicationActivationPolicyRegular
                                             : NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        NSRect screen = NSScreen.mainScreen.visibleFrame;
        if (argc==2 && !strcmp(argv[1], "--overlay")) {
            // A foreign, non-layer-0 overlay from another process.
            NSPanel *panel = [[NSPanel alloc]
                initWithContentRect:NSMakeRect(NSMinX(screen) + 30, NSMinY(screen) + 35, 500, 320)
                          styleMask:NSWindowStyleMaskBorderless
                            backing:NSBackingStoreBuffered
                              defer:NO];
            panel.releasedWhenClosed = NO;
            panel.opaque = YES;
            panel.backgroundColor = NSColor.blueColor;
            panel.level = NSStatusWindowLevel;
            panel.hidesOnDeactivate = NO;
            [panel orderFrontRegardless];
            printf("%d %ld %ld\n", getpid(), (long)panel.windowNumber, 0L);
            fflush(stdout);
            [NSApp run];
            return 0;
        }
        NSRect rect = NSMakeRect(NSMinX(screen) + 30, NSMinY(screen) + 35, 220, 140);
        BOOL showcase = argc==2 && !strcmp(argv[1], "--showcase");
        if(showcase) rect.size=NSMakeSize(580,365);
        if(inputMode) rect.size=NSMakeSize(420,260);
        NSWindow *target = coloredWindow(@"rd-seamless green", NSColor.greenColor, rect);
        if(showcase){target.title=@"城市色彩采样";showSampleDocument(target);}
        if(inputMode){
            target.title=@"rd-seamless input";
            inputCounter=[[RdFixtureInput alloc] init];
            inputField=[[NSTextField alloc] initWithFrame:NSMakeRect(24,170,260,28)];
            inputField.stringValue=@"";
            inputField.placeholderString=@"type here";
            [target.contentView addSubview:inputField];
            inputButton=[NSButton buttonWithTitle:@"press" target:inputCounter action:@selector(bump:)];
            inputButton.frame=NSMakeRect(300,170,96,28);
            [target.contentView addSubview:inputButton];
        }
        NSWindow *cover = coloredWindow(@"rd-seamless red", NSColor.redColor, rect);
        if(inputMode){
            coverField=[[NSTextField alloc] initWithFrame:NSMakeRect(24,170,260,28)];
            coverField.stringValue=@"";
            coverField.placeholderString=@"sibling";
            [cover.contentView addSubview:coverField];
        }
        [target orderFrontRegardless];
        [cover orderFrontRegardless];
        [target display];
        [cover display];
        printf("%d %ld %ld\n", getpid(), (long)target.windowNumber, (long)cover.windowNumber);
        fflush(stdout);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            char line[64];
            while (fgets(line, sizeof line, stdin)) {
                NSString *cmd = [[NSString stringWithUTF8String:line]
                    stringByTrimmingCharactersInSet:NSCharacterSet
                                                        .whitespaceAndNewlineCharacterSet];
                dispatch_sync(dispatch_get_main_queue(), ^{
                    if ([cmd isEqual:@"cover"]) {
                        [target orderFrontRegardless];
                        [cover orderFrontRegardless];
                    } else if ([cmd isEqual:@"ambiguous"]) {
                        [target setFrame:cover.frame display:YES];
                        target.title = cover.title;
                    } else if ([cmd isEqual:@"unique"]) {
                        target.title = @"rd-seamless green";
                    } else if ([cmd isEqual:@"hide"]) {
                        [target orderOut:nil];
                    } else if ([cmd isEqual:@"geometry"]) {
                        NSRect frame = target.frame;
                        frame.origin.x += 20;
                        frame.origin.y += 12;
                        frame.size.width += 30;
                        frame.size.height += 8;
                        [target setFrame:frame display:YES];
                    } else if ([cmd isEqual:@"restore"]) {
                        [target deminiaturize:nil];
                    }
                    if ([cmd isEqual:@"capture-cycle"]) {
                        void *handle = NULL;
                        int confirmed = 0;
                        for (int round = 0; round < 3; ++round) {
                            RdMacResult frame = rd_mac_capture_frame((uint32_t)target.windowNumber, getpid(), &handle);
                            BOOL received = frame.status == 0 && frame.length > 0;
                            if (!received) fprintf(stderr, "capture cycle %d frame error %d: %.*s\n", round, frame.status, (int)frame.length, frame.bytes ? (char *)frame.bytes : "");
                            rd_mac_free(frame.bytes);
                            int stopped = rd_mac_capture_stop(handle);
                            handle = NULL;
                            if (stopped != 0) fprintf(stderr, "capture cycle %d stop failed (%d)\n", round, stopped);
                            if (!received || stopped != 0) break;
                            confirmed++;
                        }
                        printf("stopped %d\n", confirmed);
                    } else if ([cmd hasPrefix:@"pixels-"]) {
                        NSWindow *w = [cmd isEqual:@"pixels-red"] ? cover : target;
                        RdMacResult r =
                            rd_mac_window(6, (uint32_t)w.windowNumber, getpid(), 0, 0, NULL);
                        if (r.status == 0 && r.bytes && r.width && r.height) {
                            uint8_t *p =
                                (uint8_t *)r.bytes + (r.height / 2) * r.stride + (r.width / 2) * 4;
                            printf("ok %u %u %u %u %u %u\n", r.width, r.height, p[0], p[1], p[2],
                                   p[3]);
                        } else
                            printf("error %d %.*s\n", r.status, (int)r.length,
                                   r.bytes ? (char *)r.bytes : "");
                        rd_mac_free(r.bytes);
                    } else if ([cmd isEqual:@"bounds"]) {
                        NSData *json = [NSJSONSerialization
                            dataWithJSONObject:@[ globalBounds(target), globalBounds(cover) ]
                                       options:0
                                         error:NULL];
                        fwrite(json.bytes, 1, json.length, stdout);
                        putchar('\n');
                    } else if ([cmd isEqual:@"order"]) {
                        NSArray *rows = CFBridgingRelease(CGWindowListCopyWindowInfo(
                            kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
                        NSMutableArray *ids = [NSMutableArray array];
                        for (NSDictionary *row in rows)
                            if ([row[(id)kCGWindowOwnerPID] intValue] == getpid())
                                [ids addObject:row[(id)kCGWindowNumber]];
                        printf("%ld %ld\n", (long)[ids indexOfObject:@(target.windowNumber)],
                               (long)[ids indexOfObject:@(cover.windowNumber)]);
                    } else if ([cmd isEqual:@"state"]) {
                        printf("%d %d %d %d\n", target.isMiniaturized, target.isVisible,
                               cover.isMiniaturized, cover.isVisible);
                    } else if ([cmd isEqual:@"solo"]) {
                        [cover orderOut:nil];
                        [target orderFrontRegardless];
                        puts("ok");
                    } else if ([cmd isEqual:@"focus-cover"]) {
                        [cover makeKeyAndOrderFront:nil];
                        puts("ok");
                    } else if ([cmd isEqual:@"cover-front"]) {
                        [target orderFrontRegardless];
                        [cover orderFrontRegardless];
                        puts("ok");
                    } else if ([cmd isEqual:@"frontmost"]) {
                        printf("%d\n",
                               NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier ==
                                   getpid());
                    } else if ([cmd isEqual:@"field-point"] && inputField) {
                        double nx = 0, ny = 0;
                        normalizedCenter(target, inputField, &nx, &ny);
                        printf("%.6f %.6f\n", nx, ny);
                    } else if ([cmd isEqual:@"button-point"] && inputButton) {
                        double nx = 0, ny = 0;
                        normalizedCenter(target, inputButton, &nx, &ny);
                        printf("%.6f %.6f\n", nx, ny);
                    } else if ([cmd isEqual:@"fields"] && inputField) {
                        printf("text=%s clicks=%ld\n", inputField.stringValue.UTF8String,
                               (long)inputCounter.clicks);
                    } else if ([cmd isEqual:@"bg-point"]) {
                        double nx = 0, ny = 0;
                        normalizedWindowPoint(target, NSMakePoint(200, 40), &nx, &ny);
                        printf("%.6f %.6f\n", nx, ny);
                    } else if ([cmd isEqual:@"panel-on"]) {
                        if (!selfPanel) {
                            NSRect frame = target.frame;
                            selfPanel = [[NSPanel alloc]
                                initWithContentRect:NSMakeRect(NSMinX(frame), NSMinY(frame),
                                                               NSWidth(frame), NSHeight(frame))
                                          styleMask:NSWindowStyleMaskBorderless
                                            backing:NSBackingStoreBuffered
                                              defer:NO];
                            selfPanel.releasedWhenClosed = NO;
                            selfPanel.opaque = YES;
                            selfPanel.backgroundColor = NSColor.blueColor;
                            selfPanel.level = NSStatusWindowLevel;
                            selfPanel.hidesOnDeactivate = NO;
                        }
                        [selfPanel orderFrontRegardless];
                        puts("ok");
                    } else if ([cmd isEqual:@"panel-off"]) {
                        [selfPanel orderOut:nil];
                        puts("ok");
                    } else if ([cmd isEqual:@"untitled"]) {
                        target.title = @"";
                        puts("ok");
                    } else if ([cmd isEqual:@"retitle"]) {
                        target.title = @"rd-seamless input";
                        puts("ok");
                    } else if ([cmd isEqual:@"cover-fields"] && coverField) {
                        printf("text=%s\n", coverField.stringValue.UTF8String);
                    } else if ([cmd isEqual:@"reset"] && inputField) {
                        inputField.stringValue = @"";
                        if (coverField) coverField.stringValue = @"";
                        inputCounter.clicks = 0;
                        puts("ok");
                    } else {
                        puts("ok");
                    }
                    fflush(stdout);
                });
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [NSApp terminate:nil];
            });
        });
        [NSApp run];
    }
    return 0;
}
