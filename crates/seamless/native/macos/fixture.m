// Dedicated native test windows. All commands act only on these two NSWindows.
#import "backend.h"
#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>
#import <stdio.h>
#import "showcase.h"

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
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        NSRect screen = NSScreen.mainScreen.visibleFrame;
        NSRect rect = NSMakeRect(NSMinX(screen) + 30, NSMinY(screen) + 35, 220, 140);
        BOOL showcase = argc==2 && !strcmp(argv[1], "--showcase");
        if(showcase) rect.size=NSMakeSize(580,365);
        NSWindow *target = coloredWindow(@"rd-seamless green", NSColor.greenColor, rect);
        if(showcase){target.title=@"城市色彩采样";showSampleDocument(target);}
        NSWindow *cover = coloredWindow(@"rd-seamless red", NSColor.redColor, rect);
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
