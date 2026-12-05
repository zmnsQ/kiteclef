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
    BOOL accountWindows = [selection[@"account_windows"] boolValue];
    BOOL axAllowed = AXIsProcessTrusted();
    pid_t front = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
    int index = -1;
    for (NSDictionary *row in cg) {
        ++index;
        NSNumber *window = selection[@"window_id"];
        if ((window && window.unsignedIntValue != windowID(row)) || !isWindow(row))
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
        if (accountWindows && ([row[(id)kCGWindowSharingState] intValue] == kCGWindowSharingNone ||
                               !app.bundleIdentifier.length)) continue;
        if (selection && !accountWindows && ![selection[@"pids"] containsObject:@(pid)] &&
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
        if (accountWindows && ax && ([axGet(ax, kAXModalAttribute) boolValue] ||
             [axGet(ax, CFSTR("AXSheets")) count] || [axGet(ax,kAXSubroleAttribute) isEqual:(__bridge NSString *)kAXDialogSubrole] ||
             [axGet(ax,kAXSubroleAttribute) isEqual:(__bridge NSString *)kAXSystemDialogSubrole])) continue;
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
// Actions start at the one leased AXWindow. A system-wide hit test could
// return an overlapping window from another application.
static void targetsAt(id node, CGPoint point, NSString *kind, int depth, int *visited,
                      BOOL *incomplete, NSMutableArray *matches) {
    if (!node || *incomplete || matches.count > 1) return;
    if (++*visited > 384 || depth > 18) { *incomplete = YES; return; }
    NSString *role = axGet(node, kAXRoleAttribute);
    NSString *subrole = axGet(node, kAXSubroleAttribute);
    if ([role isEqual:(__bridge NSString *)kAXSheetRole] ||
        [subrole isEqual:(__bridge NSString *)kAXSecureTextFieldSubrole] ||
        [role isEqual:@"AXWebArea"] || [role isEqual:@"AXDialog"]) return;
    CGRect bounds;
    BOOL geometric = axRect(node, &bounds);
    if (geometric && !CGRectContainsPoint(bounds, point)) return;
    if ([kind isEqual:@"scroll"] && geometric && [role isEqual:(__bridge NSString *)kAXScrollAreaRole]) {
        if (![matches containsObject:node]) [matches addObject:node];
        // Nested scroll areas under the pointer are ambiguous.
    }
    BOOL text = [kind isEqual:@"set_text"];
    BOOL candidate = text ? ([role isEqual:@"AXTextField"] || [role isEqual:@"AXTextArea"]) :
                            ([role isEqual:@"AXCheckBox"] || [role isEqual:@"AXRadioButton"] ||
                             ([role isEqual:@"AXButton"] && ![@[@"AXCloseButton",@"AXMinimizeButton",@"AXZoomButton",@"AXFullScreenButton"] containsObject:subrole ?: @""]));
    if (![kind isEqual:@"scroll"] && candidate && geometric) {
        if ([axGet(node,kAXEnabledAttribute) boolValue] && ![matches containsObject:node]) [matches addObject:node];
        return;
    }
    id children = axGet(node,kAXChildrenAttribute);
    if ([children isKindOfClass:NSArray.class]) {
        for (id child in children) targetsAt(child,point,kind,depth+1,visited,incomplete,matches);
    }
}

static RdMacResult backgroundAction(CGWindowID wid, pid_t pid, CGPoint point, NSDictionary *payload, id previous, void **selectedField) {
    if (!AXIsProcessTrusted() || !CGPreflightScreenCaptureAccess()) return status(2);
    NSDictionary *frame = payload[@"bounds"], *action=payload[@"action"];
    if (![frame isKindOfClass:NSDictionary.class] || ![action isKindOfClass:NSDictionary.class]) return status(3);
    CGRect expected = CGRectMake([frame[@"x"] doubleValue],[frame[@"y"] doubleValue],
                                 [frame[@"w"] doubleValue],[frame[@"h"] doubleValue]);
    NSString *kind=action[@"kind"], *text=action[@"text"];
    BOOL replace=[kind isEqual:@"set_text"];
    BOOL scroll=[kind isEqual:@"scroll"];
    if ((!replace && !scroll && ![kind isEqual:@"press"]) ||
        (replace && (![text isKindOfClass:NSString.class] || [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]>4096))) return status(3);
    id app=axApp(pid);
    AXUIElementSetMessagingTimeout((__bridge AXUIElementRef)app,.5);
    id selected=nil, target=nil; BOOL selectingText=NO;
    for (int pass=0;pass<2;pass++) {
        NSArray *cg=cgRows(); NSDictionary *row=findWindow(cg,wid);
        if (!row || owner(row)!=pid || ![row[(id)kCGWindowIsOnscreen] boolValue] ||
            [row[(id)kCGWindowSharingState] intValue]==kCGWindowSharingNone) return status(1);
        CGRect live=rectFor(row);
        if (!CGRectContainsPoint(live,point) || !matchGeom(live,expected)) return status(1);
        id win=resolveAX(row,cg,axWindowSnapshot(app,pid));
        if (!win || [axGet(win,kAXModalAttribute) boolValue] || [axGet(win,CFSTR("AXSheets")) count] ||
            (pass && ![selected isEqual:win])) return status(3);
        NSMutableArray *matches=[NSMutableArray array]; int visited=0;BOOL incomplete=NO;
        targetsAt(win,point,kind,0,&visited,&incomplete,matches);
        if (!incomplete && !matches.count && !replace && !scroll) {
            visited=0;
            targetsAt(win,point,@"set_text",0,&visited,&incomplete,matches);
            selectingText=YES;
        }
        if (incomplete || matches.count!=1 || (pass && ![target isEqual:matches[0]])) return status(3);
        selected=win;target=matches[0];
    }
    AXUIElementRef el=(__bridge AXUIElementRef)target;
    if (scroll) {
        double dx=[action[@"dx"] doubleValue], dy=[action[@"dy"] doubleValue];
        BOOL horizontal=fabs(dx)>fabs(dy);
        double delta=horizontal?dx:dy;
        if (!isfinite(delta) || fabs(delta)>12 || delta==0) return status(3);
        id bar=axGet(target, horizontal?kAXHorizontalScrollBarAttribute:kAXVerticalScrollBarAttribute);
        if (!bar || ![axGet(bar,kAXRoleAttribute) isEqual:(__bridge NSString *)kAXScrollBarRole]) return status(3);
        NSNumber *value=axGet(bar,kAXValueAttribute);
        Boolean writable=false;
        AXUIElementRef scrollbar=(__bridge AXUIElementRef)bar;
        if (![value isKindOfClass:NSNumber.class] ||
            AXUIElementIsAttributeSettable(scrollbar,kAXValueAttribute,&writable)!=kAXErrorSuccess || !writable) return status(3);
        double next=fmax(0, fmin(1, value.doubleValue + delta * .035));
        return axStatus(AXUIElementSetAttributeValue(scrollbar,kAXValueAttribute,(__bridge CFNumberRef)@(next)));
    }
    if (replace || selectingText) {
        Boolean writable=false;
        if (AXUIElementIsAttributeSettable(el,kAXValueAttribute,&writable)!=kAXErrorSuccess || !writable) return status(3);
        if (selectingText) {
            *selectedField=(__bridge_retained void *)target;
            return status(0);
        }
        if (!previous || ![target isEqual:previous]) return status(3);
        return axStatus(AXUIElementSetAttributeValue(el,kAXValueAttribute,(__bridge CFStringRef)text));
    }
    CFArrayRef raw=NULL;
    if (AXUIElementCopyActionNames(el,&raw)!=kAXErrorSuccess || !raw) return status(3);
    NSArray *actions=CFBridgingRelease(raw);
    if (![actions containsObject:(__bridge NSString *)kAXPressAction]) return status(3);
    return axStatus(AXUIElementPerformAction(el,kAXPressAction));
}

RdMacResult rd_mac_background(uint32_t wid,int32_t pid,int32_t x,int32_t y,const char *json,
                              void *previous,void **selectedField) {
    @autoreleasepool {
        if (!json || !selectedField) return status(3);
        *selectedField=NULL;
        NSDictionary *payload=[NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:json length:strlen(json)] options:0 error:NULL];
        if (![payload isKindOfClass:NSDictionary.class]) return status(3);
        return backgroundAction(wid,pid,CGPointMake(x,y),payload,(__bridge id)previous,selectedField);
    }
}
void rd_mac_release_field(void *field) { if (field) CFRelease(field); }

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
// A lease owns the stream that WindowServer attributes to this process. Keeping
// the stream explicit lets detach stop it while the resident host stays online.
API_AVAILABLE(macos(14.0))
@interface RDWindowCapture : NSObject <SCStreamOutput, SCStreamDelegate>
@property(nonatomic,strong) SCStream *stream;
@property(nonatomic,strong) dispatch_semaphore_t first;
@property(nonatomic,strong) id sample;
@property(nonatomic,strong) NSError *error;
@property(nonatomic) BOOL stopped;
@end
@implementation RDWindowCapture
- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen || !CMSampleBufferGetImageBuffer(sample)) return;
    NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false);
    NSNumber *state = attachments.firstObject[SCStreamFrameInfoStatus];
    if (!state || state.integerValue != SCFrameStatusComplete) return;
    @synchronized(self) {
        if (_stopped) return;
        BOOL first = !_sample;
        _sample = (__bridge id)sample;
        if (first) dispatch_semaphore_signal(_first);
    }
}
- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    @synchronized(self) {
        _error = error;
        _sample = nil;
        dispatch_semaphore_signal(_first);
    }
}
- (BOOL)stop {
    @synchronized(self) { _stopped = YES; _sample = nil; }
    SCStream *stream = self.stream;
    self.stream = nil;
    if (!stream) return YES;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSError *failure;
    [stream stopCaptureWithCompletionHandler:^(NSError *err) {
        failure = err;
        dispatch_semaphore_signal(done);
    }];
    BOOL replied = waitFor(done);
    [stream removeStreamOutput:self type:SCStreamOutputTypeScreen error:NULL];
    return replied && (!failure || failure.code == SCStreamErrorAttemptToStopStreamState);
}
@end

API_AVAILABLE(macos(14.0))
static RdMacResult startCapture(CGWindowID wid, pid_t expectedPid, void **handle) {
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
    c.queueDepth = 3;
    c.minimumFrameInterval = CMTimeMake(1, 30);
    RDWindowCapture *owner = [RDWindowCapture new];
    owner.first = dispatch_semaphore_create(0);
    SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:c delegate:owner];
    owner.stream = stream;
    NSError *outputError = nil;
    if (![stream addStreamOutput:owner type:SCStreamOutputTypeScreen
            sampleHandlerQueue:dispatch_queue_create("kiteclef.window.capture", DISPATCH_QUEUE_SERIAL)
            error:&outputError]) {
        owner.stream = nil;
        return failed(outputError.localizedDescription ?: @"Cannot open window capture");
    }
    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    [stream startCaptureWithCompletionHandler:^(NSError *err) {
        failure = err;
        // A delayed start must not outlive a timed-out open.
        @synchronized(owner) {
            if (!err && owner.stopped) [stream stopCaptureWithCompletionHandler:^(NSError *unused){ (void)unused; }];
        }
        dispatch_semaphore_signal(started);
    }];
    if (!waitFor(started) || failure || !waitFor(owner.first)) {
        [owner stop];
        return failed(failure.localizedDescription ?: @"Window stream did not start");
    }
    *handle = (__bridge_retained void *)owner;
    return status(0);
}

RdMacResult rd_mac_capture_frame(uint32_t wid, int32_t pid, void **handle) {
    @autoreleasepool {
        if (!handle) return status(3);
        if (@available(macOS 14.0, *)) {
            if (*handle == NULL) {
                RdMacResult open = startCapture(wid, pid, handle);
                if (open.status) return open;
            }
            if (pid != getpid() && !CGPreflightScreenCaptureAccess()) return status(2);
            NSDictionary *row = findWindow(cgRows(), wid);
            if (!row || owner(row) != pid) return status(1);
            RDWindowCapture *capture = (__bridge RDWindowCapture *)*handle;
            __attribute__((objc_precise_lifetime)) id sample;
            @synchronized(capture) {
                if (capture.error) return failed(capture.error.localizedDescription);
                sample = capture.sample;
            }
            if (!sample) return failed(@"No window image received");
            CVPixelBufferRef buf = CMSampleBufferGetImageBuffer((__bridge CMSampleBufferRef)sample);
            if (!buf || CVPixelBufferGetPixelFormatType(buf) != kCVPixelFormatType_32BGRA ||
                CVPixelBufferLockBaseAddress(buf,kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
                return failed(@"Invalid window image");
            size_t cols = CVPixelBufferGetWidth(buf), rows = CVPixelBufferGetHeight(buf);
            size_t pitch = CVPixelBufferGetBytesPerRow(buf), tight = 4 * cols;
            const uint8_t *src = CVPixelBufferGetBaseAddress(buf);
            RdMacResult r = status(4);
            if (src && cols && rows && cols <= 16384 && rows <= 16384 &&
                pitch >= tight && cols * rows <= 64 * 1024 * 1024) {
                r.bytes = malloc(tight * rows);
                if (r.bytes) {
                    for (size_t y=0; y<rows; y++) memcpy((uint8_t *)r.bytes+y*tight,src+y*pitch,tight);
                    r.status=0; r.width=(uint32_t)cols; r.height=(uint32_t)rows;
                    r.stride=(uint32_t)tight; r.length=tight*rows;
                }
            }
            CVPixelBufferUnlockBaseAddress(buf,kCVPixelBufferLock_ReadOnly);
            return r;
        }
        return status(3);
    }
}
int32_t rd_mac_capture_stop(void *handle) {
    @autoreleasepool {
        if (@available(macOS 14.0, *)) {
            RDWindowCapture *owner = CFBridgingRelease(handle);
            return !owner || [owner stop] ? 0 : 4;
        }
        return 3;
    }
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
            void *handle = NULL;
            RdMacResult result = rd_mac_capture_frame(wid, pid, &handle);
            if (handle) rd_mac_capture_stop(handle);
            return result;
        }
        if (op == 7)
            return launch(bundle ? [NSString stringWithUTF8String:bundle] : nil);
        return control(wid, pid, op, a, b);
    }
}
void rd_mac_free(void *bytes) { free(bytes); }
