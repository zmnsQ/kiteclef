#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <math.h>

#import "backend.h"

static RdMacResult status(int code) { return (RdMacResult){.status = code}; }
static RdMacResult dataResult(NSData *data, int code) {
    RdMacResult r = status(code);
    r.length = data.length;
    if (r.length) {
        r.bytes = malloc(r.length);
        if (!r.bytes)
            return status(4);
        memcpy(r.bytes, data.bytes, r.length);
    }
    return r;
}
static RdMacResult failed(NSString *reason) {
    return dataResult([reason dataUsingEncoding:NSUTF8StringEncoding], 4);
}

static NSArray<NSDictionary *> *cgRows(void) {
    return CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
}
static pid_t owner(NSDictionary *row) { return [row[(id)kCGWindowOwnerPID] intValue]; }
static CGWindowID windowID(NSDictionary *row) {
    return [row[(id)kCGWindowNumber] unsignedIntValue];
}
static CGRect rectFor(NSDictionary *row) {
    CGRect rect = CGRectZero;
    NSDictionary *bounds = row[(id)kCGWindowBounds];
    if (bounds)
        CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bounds, &rect);
    return rect;
}
static BOOL isWindow(NSDictionary *row) {
    CGRect r = rectFor(row);
    return owner(row) > 0 && windowID(row) && [row[(id)kCGWindowLayer] intValue] == 0 &&
           isfinite(r.origin.x) && isfinite(r.origin.y) && r.size.width >= 1 &&
           r.size.height >= 1 && r.size.width <= INT32_MAX && r.size.height <= INT32_MAX;
}
static NSDictionary *findWindow(NSArray *rows, CGWindowID wid) {
    for (NSDictionary *row in rows)
        if (windowID(row) == wid && isWindow(row))
            return row;
    return nil;
}
static CGFloat scaleAt(CGRect r) {
    CGDirectDisplayID ids[32];
    uint32_t n = 0;
    if (CGGetDisplaysWithRect(r, 32, ids, &n) != kCGErrorSuccess || !n)
        return 1;
    CGDirectDisplayID best = ids[0];
    CGFloat area = 0;
    for (uint32_t i = 0; i < n; ++i) {
        CGRect overlap = CGRectIntersection(r, CGDisplayBounds(ids[i]));
        CGFloat a = overlap.size.width * overlap.size.height;
        if (a > area) {
            area = a;
            best = ids[i];
        }
    }
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(best);
    if (!mode)
        return 1;
    size_t points = CGDisplayModeGetWidth(mode), pixels = CGDisplayModeGetPixelWidth(mode);
    CGDisplayModeRelease(mode);
    return points && pixels ? (CGFloat)pixels / points : 1;
}

static id axGet(id element, CFStringRef attr) {
    if (!element)
        return nil;
    CFTypeRef value = NULL;
    AXError e = AXUIElementCopyAttributeValue((__bridge AXUIElementRef)element, attr, &value);
    return e == kAXErrorSuccess ? CFBridgingRelease(value) : nil;
}
static id axApp(pid_t pid) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (!app)
        return nil;
    AXUIElementSetMessagingTimeout(app, 0.4);
    return CFBridgingRelease(app);
}
static BOOL matchGeom(CGRect a, CGRect b) {
    // CG windows and AX attributes can round the same origin/extent differently.
    return fabs(a.origin.x - b.origin.x) < 0.51 && fabs(a.origin.y - b.origin.y) < 0.51 &&
           fabs(a.size.width - b.size.width) < 0.51 && fabs(a.size.height - b.size.height) < 0.51;
}
static BOOL axRect(id ax, CGRect *r) {
    id p = axGet(ax, kAXPositionAttribute), s = axGet(ax, kAXSizeAttribute);
    if (!p || !s || CFGetTypeID((__bridge CFTypeRef)p) != AXValueGetTypeID() ||
        CFGetTypeID((__bridge CFTypeRef)s) != AXValueGetTypeID())
        return NO;
    return AXValueGetValue((__bridge AXValueRef)p, kAXValueCGPointType, &r->origin) &&
           AXValueGetValue((__bridge AXValueRef)s, kAXValueCGSizeType, &r->size);
}

// Read each AX geometry once per process snapshot. Resolving every CG window by
// querying every AX window again would multiply synchronous cross-process IPC.
static NSArray *axWindowSnapshot(id app, pid_t pid) {
    NSArray *windows = axGet(app, kAXWindowsAttribute);
    if (![windows isKindOfClass:NSArray.class])
        return @[];
    NSMutableArray *snapshot = [NSMutableArray arrayWithCapacity:windows.count];
    for (id win in windows) {
        pid_t actual = 0;
        CGRect bounds;
        if (AXUIElementGetPid((__bridge AXUIElementRef)win, &actual) != kAXErrorSuccess ||
            actual != pid)
            continue;
        NSString *title = axGet(win, kAXTitleAttribute);
        if (title.length && axRect(win, &bounds)) {
            [snapshot addObject:@{
                @"element" : win,
                @"title" : title,
                @"bounds" : [NSValue valueWithRect:bounds]
            }];
        }
    }
    return snapshot;
}

// Apple supplies window-server IDs in CG/SCK and accessibility element handles
// in AX. Never fall back to the focused window or choose the first title match.
static id resolveAX(NSDictionary *wanted, NSArray *cg, NSArray *windows) {
    NSString *title = wanted[(id)kCGWindowName];
    if (!title.length || ![windows isKindOfClass:NSArray.class])
        return nil;
    CGRect bounds = rectFor(wanted);
    NSUInteger matches = 0;
    for (NSDictionary *row in cg) {
        if (owner(row) == owner(wanted) && windowID(row) != windowID(wanted) && isWindow(row) &&
            [title isEqual:row[(id)kCGWindowName]] && matchGeom(bounds, rectFor(row)))
            return nil;
    }
    id found = nil;
    for (NSDictionary *candidate in windows) {
        if (![title isEqual:candidate[@"title"]] ||
            !matchGeom(bounds, [candidate[@"bounds"] rectValue]))
            continue;
        found = candidate[@"element"];
        ++matches;
    }
    return matches == 1 ? found : nil;
}
static BOOL isZoomed(id ax) {
    if ([axGet(ax, CFSTR("AXFullScreen")) boolValue])
        return YES;
    id zoom = axGet(ax, kAXZoomButtonAttribute);
    id value = axGet(zoom, kAXValueAttribute);
    return [value isKindOfClass:NSNumber.class] && [value boolValue];
}
static RdMacResult list(NSDictionary *selection) {
    NSArray *cg = cgRows();
    if (!cg)
        return failed(@"WindowServer is unavailable");
    NSMutableArray *output = [NSMutableArray array];
    NSMutableDictionary *windowsByPid = [NSMutableDictionary dictionary];
    NSMutableDictionary *focusedByPid = [NSMutableDictionary dictionary];
    BOOL axAllowed = AXIsProcessTrusted();
    pid_t front = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
    int index = -1;
    for (NSDictionary *row in cg) {
        ++index;
        if (!isWindow(row))
            continue;
        pid_t pid = owner(row);
        NSRunningApplication *app =
            [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (!app || app.activationPolicy == NSApplicationActivationPolicyProhibited)
            continue;
        NSString *name = app.localizedName ?: row[(id)kCGWindowOwnerName] ?: @"";
        NSString *identity = app.bundleIdentifier ?: app.executableURL.path ?: @"";
        // During approved capture, only inspect accessibility metadata for
        // processes or apps covered by this local selection.
        if (selection && ![selection[@"pids"] containsObject:@(pid)] &&
            ![selection[@"apps"] containsObject:identity]) continue;
        NSString *title = row[(id)kCGWindowName] ?: @"";
        CGRect r = rectFor(row);
        id ax = nil;
        if (axAllowed && title.length) {
            if (!windowsByPid[@(pid)]) {
                id ownerApp = axApp(pid);
                windowsByPid[@(pid)] = axWindowSnapshot(ownerApp, pid);
                if (pid == front)
                    focusedByPid[@(pid)] = axGet(ownerApp, kAXFocusedWindowAttribute);
            }
            ax = resolveAX(row, cg, windowsByPid[@(pid)]);
        }
        BOOL minimized = [axGet(ax, kAXMinimizedAttribute) boolValue];
        if (![row[(id)kCGWindowIsOnscreen] boolValue] && !minimized)
            continue;
        NSString *state = @"normal";
        if (minimized)
            state = @"minimized";
        else if (ax && isZoomed(ax))
            state = @"maximized";
        else if (ax && [focusedByPid[@(pid)] isEqual:ax])
            state = @"focused";
        id close = axGet(ax, kAXCloseButtonAttribute);
        [output addObject:@{
            @"id" : @(windowID(row)),
            @"pid" : @(pid),
            @"app_name" : name,
            @"bundle_or_exe" : identity,
            @"title" : title,
            @"bounds" : @{
                @"x" : @(llround(r.origin.x)),
                @"y" : @(llround(r.origin.y)),
                @"w" : @(llround(r.size.width)),
                @"h" : @(llround(r.size.height))
            },
            @"scale" : @(scaleAt(r)),
            @"state" : state,
            @"z_order" : @(index),
            @"closable" : @([axGet(close, kAXEnabledAttribute) boolValue])
        }];
    }
    NSError *error;
    NSData *json = [NSJSONSerialization dataWithJSONObject:output options:0 error:&error];
    return json ? dataResult(json, 0) : failed(error.localizedDescription);
}
static RdMacResult axStatus(AXError code) {
    switch (code) {
    case kAXErrorSuccess:
        return status(0);
    case kAXErrorInvalidUIElement:
        return status(1);
    case kAXErrorAPIDisabled:
        return status(2);
    case kAXErrorAttributeUnsupported:
    case kAXErrorActionUnsupported:
    case kAXErrorNotImplemented:
        return status(3);
    default:
        return failed([NSString stringWithFormat:@"AX operation failed (%d)", (int)code]);
    }
}
static RdMacResult control(CGWindowID wid, pid_t expectedPid, int op, int64_t a, int64_t b) {
    if (!AXIsProcessTrusted())
        return status(2);
    NSArray *cg = cgRows();
    NSDictionary *row = findWindow(cg, wid);
    if (!row || owner(row) != expectedPid)
        return status(1);
    if (![(NSString *)row[(id)kCGWindowName] length] && expectedPid != getpid() &&
        !CGPreflightScreenCaptureAccess())
        return status(2);
    id app = axApp(expectedPid);
    id win = resolveAX(row, cg, axWindowSnapshot(app, expectedPid));
    if (!win)
        return failed(@"No unique public accessibility window matches this CGWindowID");
    // Recheck both sources after AX IPC. On a move/close/replacement race,
    // use no other handle. AX also invalidates a destroyed element.
    NSArray *latest = cgRows();
    NSDictionary *current = findWindow(latest, wid);
    if (!current || owner(current) != expectedPid)
        return status(1);
    id verified = resolveAX(current, latest, axWindowSnapshot(app, expectedPid));
    if (![win isEqual:verified])
        return failed(@"Window identity changed before AX action");
    if (![current[(id)kCGWindowIsOnscreen] boolValue] &&
        ![axGet(win, kAXMinimizedAttribute) boolValue])
        return status(1);
    AXUIElementRef ax = (__bridge AXUIElementRef)win;
    if (op == 1) {
        if ([axGet(win, kAXMinimizedAttribute) boolValue]) {
            AXError err = AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute, kCFBooleanFalse);
            if (err != kAXErrorSuccess)
                return axStatus(err);
        }
        AXError err = AXUIElementPerformAction(ax, kAXRaiseAction);
        if (err != kAXErrorSuccess)
            return axStatus(err);
        err = AXUIElementSetAttributeValue(ax, kAXMainAttribute, kCFBooleanTrue);
        if (err != kAXErrorSuccess)
            return axStatus(err);
        // App activation may choose another key window; verify it after raising.
        NSRunningApplication *running =
            [NSRunningApplication runningApplicationWithProcessIdentifier:expectedPid];
        if (![running activateWithOptions:0])
            return failed(@"Application refused focus");
        for (int i = 0; i < 20; ++i) {
            if ([axGet(app, kAXFocusedWindowAttribute) isEqual:win] &&
                NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == expectedPid)
                return status(0);
            [NSThread sleepForTimeInterval:0.02];
        }
        return failed(@"Window did not receive focus");
    }
    if (op == 2 || op == 3) {
        if (op == 3 && (a < 1 || b < 1))
            return failed(@"Invalid window size");
        CGPoint point = CGPointMake(a, b);
        CGSize size = CGSizeMake(a, b);
        AXValueRef value = op == 2 ? AXValueCreate(kAXValueCGPointType, &point)
                                   : AXValueCreate(kAXValueCGSizeType, &size);
        if (!value)
            return failed(@"Could not encode AX geometry");
        AXError err = AXUIElementSetAttributeValue(
            ax, op == 2 ? kAXPositionAttribute : kAXSizeAttribute, value);
        CFRelease(value);
        return axStatus(err);
    }
    if (op == 4)
        return axStatus(AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute, kCFBooleanTrue));
    if (op == 5) {
        id close = axGet(win, kAXCloseButtonAttribute);
        if (!close || ![axGet(close, kAXEnabledAttribute) boolValue])
            return status(3);
        return axStatus(AXUIElementPerformAction((__bridge AXUIElementRef)close, kAXPressAction));
    }
    return status(3);
}

static BOOL waitFor(dispatch_semaphore_t done) {
    if (![NSThread isMainThread])
        return dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC)) ==
               0;
    // A native desktop host may call from the Cocoa main thread.
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:8];
    while (dispatch_semaphore_wait(done, DISPATCH_TIME_NOW) != 0) {
        if (deadline.timeIntervalSinceNow <= 0)
            return NO;
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    return YES;
}
API_AVAILABLE(macos(14.0))
static RdMacResult capture(CGWindowID wid, pid_t expectedPid) {
    BOOL screenAllowed = CGPreflightScreenCaptureAccess();
    BOOL ownOnly = expectedPid == getpid() && !screenAllowed;
    if (!ownOnly && !screenAllowed)
        return status(2);
    NSArray *cg = cgRows();
    NSDictionary *row = findWindow(cg, wid);
    if (!row || owner(row) != expectedPid)
        return status(1);
    if (![row[(id)kCGWindowIsOnscreen] boolValue]) {
        if (!AXIsProcessTrusted())
            return status(1);
        id win = resolveAX(row, cg, axWindowSnapshot(axApp(expectedPid), expectedPid));
        if (![axGet(win, kAXMinimizedAttribute) boolValue])
            return status(1);
    }
    __block SCShareableContent *content;
    __block NSError *failure;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    void (^receive)(SCShareableContent *, NSError *) = ^(SCShareableContent *result, NSError *err) {
        content = result;
        failure = err;
        dispatch_semaphore_signal(done);
    };
    if (ownOnly) {
        if (@available(macOS 14.4, *)) {
            [SCShareableContent getCurrentProcessShareableContentWithCompletionHandler:receive];
        } else {
            return status(2);
        }
    } else {
        [SCShareableContent getShareableContentExcludingDesktopWindows:YES
                                                   onScreenWindowsOnly:NO
                                                     completionHandler:receive];
    }
    if (!waitFor(done))
        return failed(@"ScreenCaptureKit window enumeration timed out");
    if (!content) {
        if (failure.code == SCStreamErrorUserDeclined ||
            failure.code == SCStreamErrorMissingEntitlements)
            return status(2);
        return failed(failure.localizedDescription ?: @"ScreenCaptureKit could not list windows");
    }
    SCWindow *wanted = nil;
    for (SCWindow *win in content.windows)
        if (win.windowID == wid && win.owningApplication.processID == expectedPid) {
            wanted = win;
            break;
        }
    if (!wanted)
        return status(1);
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:wanted];
    CGSize s = filter.contentRect.size;
    double width = ceil(s.width * filter.pointPixelScale),
           height = ceil(s.height * filter.pointPixelScale);
    if (!isfinite(width) || !isfinite(height) || width < 1 || height < 1 || width > 16384 ||
        height > 16384 || width * height > 64 * 1024 * 1024)
        return failed(@"Invalid single-window capture dimensions");
    SCStreamConfiguration *c = [SCStreamConfiguration new];
    c.width = (size_t)width;
    c.height = (size_t)height;
    c.pixelFormat = kCVPixelFormatType_32BGRA;
    c.showsCursor = NO;
    c.ignoreShadowsSingleWindow = YES;
    c.preservesAspectRatio = YES;
    __block NSData *pixels;
    __block uint32_t w = 0, h = 0;
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    [SCScreenshotManager
        captureSampleBufferWithFilter:filter
                        configuration:c
                    completionHandler:^(CMSampleBufferRef sb, NSError *err) {
                        failure = err;
                        CVPixelBufferRef buf = sb ? CMSampleBufferGetImageBuffer(sb) : NULL;
                        if (buf &&
                            CVPixelBufferGetPixelFormatType(buf) == kCVPixelFormatType_32BGRA &&
                            CVPixelBufferLockBaseAddress(buf, kCVPixelBufferLock_ReadOnly) ==
                                kCVReturnSuccess) {
                            size_t cols = CVPixelBufferGetWidth(buf),
                                   rows = CVPixelBufferGetHeight(buf),
                                   pitch = CVPixelBufferGetBytesPerRow(buf);
                            const uint8_t *src = CVPixelBufferGetBaseAddress(buf);
                            if (src && cols > 0 && rows > 0 && cols <= 16384 && rows <= 16384 &&
                                pitch >= 4 * cols && cols * rows <= 64 * 1024 * 1024) {
                                size_t tight = 4 * cols;
                                NSMutableData *copy = [NSMutableData dataWithLength:tight * rows];
                                for (size_t y = 0; y < rows; ++y)
                                    memcpy((uint8_t *)copy.mutableBytes + y * tight,
                                           src + y * pitch, tight);
                                pixels = copy;
                                w = (uint32_t)cols;
                                h = (uint32_t)rows;
                            }
                            CVPixelBufferUnlockBaseAddress(buf, kCVPixelBufferLock_ReadOnly);
                        }
                        dispatch_semaphore_signal(ready);
                    }];
    if (!waitFor(ready))
        return failed(@"ScreenCaptureKit screenshot timed out");
    if (!pixels) {
        if (failure.code == SCStreamErrorUserDeclined ||
            failure.code == SCStreamErrorMissingEntitlements)
            return status(2);
        if (failure.code == SCStreamErrorNoCaptureSource)
            return status(1);
        return failed(failure.localizedDescription ?: @"No BGRA single-window image received");
    }
    RdMacResult r = dataResult(pixels, 0);
    r.width = w;
    r.height = h;
    r.stride = w * 4;
    return r;
}
static RdMacResult launch(NSString *bundle) {
    if (!bundle.length)
        return status(1);
    NSURL *url = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:bundle];
    if (!url) {
        // A directly launched local .app can be running before Launch Services indexes it.
        url = [NSRunningApplication runningApplicationsWithBundleIdentifier:bundle]
                  .firstObject.bundleURL;
    }
    if (!url || ![[NSBundle bundleWithURL:url].bundleIdentifier isEqualToString:bundle])
        return status(1);
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    __block NSError *error;
    [NSWorkspace.sharedWorkspace
        openApplicationAtURL:url
               configuration:[NSWorkspaceOpenConfiguration configuration]
           completionHandler:^(NSRunningApplication *launchedApp, NSError *err) {
               (void)launchedApp;
               error = err;
               dispatch_semaphore_signal(ready);
           }];
    if (!waitFor(ready))
        return failed(@"Application launch timed out");
    return error ? failed(error.localizedDescription) : status(0);
}
RdMacResult rd_mac_window(int32_t op, uint32_t wid, int32_t pid, int64_t a, int64_t b,
                          const char *bundle) {
    @autoreleasepool {
        if (op == 0)
            return list(nil);
        if (op == 8) {
            if (!bundle) return status(2);
            NSData *data = [NSData dataWithBytes:bundle length:strlen(bundle)];
            NSDictionary *selection = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            if (![selection isKindOfClass:NSDictionary.class]) return status(2);
            return list(selection);
        }
        if (op == 6) {
            if (@available(macOS 14.0, *))
                return capture(wid, pid);
            return status(3);
        }
        if (op == 7)
            return launch(bundle ? [NSString stringWithUTF8String:bundle] : nil);
        return control(wid, pid, op, a, b);
    }
}
void rd_mac_free(void *bytes) { free(bytes); }
