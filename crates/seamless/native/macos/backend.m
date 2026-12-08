#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <math.h>
#import <dispatch/dispatch.h>
#import <os/log.h>
#import <stdatomic.h>
#import <time.h>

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
    // Secure fields and modal surfaces stay off limits. Web areas are traversed:
    // an ordinary web input is a legitimate AXTextField/AXTextArea target.
    if ([role isEqual:(__bridge NSString *)kAXSheetRole] ||
        [subrole isEqual:(__bridge NSString *)kAXSecureTextFieldSubrole] ||
        [role isEqual:@"AXDialog"]) return;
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
                             [role isEqual:@"AXSwitch"] ||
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

// Convert a screen point into the character index under it. A caret set here is
// what makes a later insert land between the click's neighbours instead of at
// the start of the field or over the whole value.
static BOOL axCaretAtPoint(id node, CGPoint point, CFIndex *outIndex) {
    AXUIElementRef el = (__bridge AXUIElementRef)node;
    AXValueRef pv = AXValueCreate(kAXValueCGPointType, &point);
    if (!pv) return NO;
    AXValueRef range = NULL;
    AXError e = AXUIElementCopyParameterizedAttributeValue(el, kAXRangeForPositionParameterizedAttribute, pv,
                                                           (CFTypeRef *)&range);
    CFRelease(pv);
    if (e != kAXErrorSuccess || !range) {
        if (range) CFRelease(range);
        return NO;
    }
    CFRange r;
    BOOL ok = AXValueGetValue(range, kAXValueCFRangeType, &r);
    CFRelease(range);
    if (!ok || r.location < 0) return NO;
    *outIndex = r.location;
    return YES;
}
static BOOL axSetCaret(id node, CFIndex index) {
    AXUIElementRef el = (__bridge AXUIElementRef)node;
    CFRange r = CFRangeMake(index, 0);
    AXValueRef v = AXValueCreate(kAXValueCFRangeType, &r);
    if (!v) return NO;
    AXError e = AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute, v);
    CFRelease(v);
    return e == kAXErrorSuccess;
}
static BOOL axSettable(id node, CFStringRef attr) {
    Boolean writable = false;
    AXUIElementRef el = (__bridge AXUIElementRef)node;
    return AXUIElementIsAttributeSettable(el, attr, &writable) == kAXErrorSuccess && writable;
}
// A retained AX element is only valid while it still belongs to the leased window.
// Re-walk the ancestry on every keystroke: a field can be replaced by a secure
// input or moved under a sheet after the click that armed it.
static BOOL axFieldBelongsToWindow(id field, id window) {
    id node = field;
    for (int i = 0; i < 24 && node; ++i) {
        NSString *role = axGet(node, kAXRoleAttribute);
        NSString *subrole = axGet(node, kAXSubroleAttribute);
        if ([role isEqual:(__bridge NSString *)kAXSheetRole] ||
            [role isEqual:@"AXDialog"] ||
            [subrole isEqual:(__bridge NSString *)kAXSecureTextFieldSubrole]) return NO;
        if ([node isEqual:window]) return YES;
        if ([role isEqual:(__bridge NSString *)kAXWindowRole]) return NO;
        id parent = axGet(node, kAXParentAttribute);
        if (!parent || [parent isEqual:node]) return NO;
        node = parent;
    }
    return NO;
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
        if (selectingText) {
            // Locate the character under the click and arm local insertion there.
            // Refuse rather than silently falling back to the start of the field.
            CFIndex index=0;
            if (!axCaretAtPoint(target,point,&index) || !axSetCaret(target,index))
                return failed(@"无法在点击位置定位远端光标");
            if (!axSettable(target,kAXSelectedTextAttribute) ||
                !axSettable(target,kAXSelectedTextRangeAttribute))
                return failed(@"远端控件不支持局部文字输入");
            *selectedField=(__bridge_retained void *)target;
            return status(0);
        }
        if (!axSettable(target,kAXValueAttribute)) return status(3);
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
// Read the substring in [start, end) from an AX text field.
static CFStringRef axTextInRange(id node, CFIndex start, CFIndex end) {
    if (end <= start) return NULL;
    CFRange r = CFRangeMake(start, end - start);
    AXValueRef v = AXValueCreate(kAXValueCFRangeType, &r);
    if (!v) return NULL;
    CFStringRef out = NULL;
    AXError e = AXUIElementCopyParameterizedAttributeValue(
        (__bridge AXUIElementRef)node, kAXStringForRangeParameterizedAttribute, v, (CFTypeRef *)&out);
    CFRelease(v);
    if (e != kAXErrorSuccess) { if (out) CFRelease(out); return NULL; }
    return out;
}
// The complete grapheme cluster before a caret: combining marks, emoji ZWJ
// sequences and surrogate pairs must be deleted as one unit, not per UTF-16 unit.
static BOOL axGraphemeBefore(id node, CFIndex caret, CFRange *out) {
    CFIndex span = 64;
    while (span <= 8192) {
        CFIndex start = MAX(0, caret - span);
        CFStringRef prefix = axTextInRange(node, start, caret);
        if (!prefix) return NO;
        NSString *s = (__bridge NSString *)prefix;
        NSUInteger n = s.length;
        NSRange last = n ? [s rangeOfComposedCharacterSequenceAtIndex:n - 1] : NSMakeRange(NSNotFound, 0);
        CFRelease(prefix);
        if (last.location == NSNotFound) return NO;
        // A cluster started before the probe window; widen and retry.
        if (last.location == 0 && start > 0) { span *= 4; continue; }
        *out = CFRangeMake(start + (CFIndex)last.location, (CFIndex)last.length);
        return YES;
    }
    return NO;
}
static BOOL axCaretMove(id node, CFIndex caret, int delta, CFIndex *out) {
    if (delta == 0) { *out = caret; return YES; }
    CFIndex pos = caret;
    if (delta < 0) {
        for (int i = 0; i < -delta; ++i) {
            CFRange unit;
            if (!axGraphemeBefore(node, pos, &unit)) return NO;
            pos = unit.location;
        }
        *out = pos;
        return YES;
    }
    NSString *value = axGet(node, kAXValueAttribute);
    if (![value isKindOfClass:NSString.class] || (NSUInteger)pos > value.length) return NO;
    for (int i = 0; i < delta && (NSUInteger)pos < value.length; ++i)
        pos = (CFIndex)NSMaxRange([value rangeOfComposedCharacterSequenceAtIndex:(NSUInteger)pos]);
    *out = pos;
    return YES;
}
// Deliver a keystroke to the field armed by an earlier click. No frame geometry
// and no point are consulted: a video refresh must not invalidate typing, and a
// frame-derived target could land on a different window after a close/reopen.
RdMacResult rd_mac_key(uint32_t wid,int32_t pid,const char *json,void *selectedField) {
    @autoreleasepool {
        if (!json || !selectedField) return status(3);
        if (!AXIsProcessTrusted() || !CGPreflightScreenCaptureAccess()) return status(2);
        NSDictionary *payload=[NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:json length:strlen(json)] options:0 error:NULL];
        NSDictionary *action=[payload isKindOfClass:NSDictionary.class] ? payload[@"action"] : nil;
        if (![action isKindOfClass:NSDictionary.class]) return status(3);
        NSString *kind=action[@"kind"];
        BOOL type=[kind isEqual:@"type"], back=[kind isEqual:@"backspace"],
             move=[kind isEqual:@"move"], moveTo=[kind isEqual:@"move_to"];
        if (!type && !back && !move && !moveTo) return status(3);
        NSString *text=type ? action[@"text"] : nil;
        if (type && (![text isKindOfClass:NSString.class] ||
                     [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]>4096)) return status(3);

        NSArray *cg=cgRows();
        NSDictionary *row=findWindow(cg,wid);
        if (!row || owner(row)!=pid || ![row[(id)kCGWindowIsOnscreen] boolValue] ||
            [row[(id)kCGWindowSharingState] intValue]==kCGWindowSharingNone) return status(1);
        id app=axApp(pid);
        id win=resolveAX(row,cg,axWindowSnapshot(app,pid));
        if (!win || [axGet(win,kAXModalAttribute) boolValue] ||
            [axGet(win,CFSTR("AXSheets")) count]) return status(3);
        id field=(__bridge id)selectedField;
        if (!axFieldBelongsToWindow(field,win)) return failed(@"输入目标已随窗口变化失效");
        NSString *role=axGet(field,kAXRoleAttribute);
        if (![role isEqual:@"AXTextField"] && ![role isEqual:@"AXTextArea"]) return status(3);
        if (![axGet(field,kAXEnabledAttribute) boolValue]) return status(3);
        if (!axSettable(field,kAXSelectedTextAttribute) ||
            !axSettable(field,kAXSelectedTextRangeAttribute)) return status(3);
        AXUIElementRef el=(__bridge AXUIElementRef)field;

        if (type) {
            // A single-line field cannot hold a newline. Refuse instead of
            // returning a success receipt that would be mistaken for a commit.
            if ([role isEqual:@"AXTextField"] &&
                [text rangeOfString:@"\n"].location != NSNotFound)
                return failed(@"单行字段不支持换行");
            return axStatus(AXUIElementSetAttributeValue(el,kAXSelectedTextAttribute,(__bridge CFStringRef)text));
        }

        id selected=axGet(field,kAXSelectedTextRangeAttribute);
        if (!selected || CFGetTypeID((__bridge CFTypeRef)selected)!=AXValueGetTypeID())
            return failed(@"无法读取远端光标位置");
        CFRange range;
        if (!AXValueGetValue((__bridge AXValueRef)selected,kAXValueCFRangeType,&range) || range.location<0)
            return failed(@"无法读取远端光标位置");

        if (back && range.length==0) {
            if (!axGraphemeBefore(field,range.location,&range)) return failed(@"无法确定删除边界");
        } else if (move) {
            NSNumber *d=action[@"delta"];
            if (![d isKindOfClass:NSNumber.class]) return status(3);
            long step=d.longValue;
            if (step < -2048 || step > 2048) return status(3);
            CFIndex caret=0;
            if (!axCaretMove(field,range.location,(int)step,&caret)) return failed(@"无法移动远端光标");
            range=CFRangeMake(caret,0);
        } else if (moveTo) {
            NSString *edge=action[@"edge"];
            NSString *value=axGet(field,kAXValueAttribute);
            if (![edge isKindOfClass:NSString.class] || ![value isKindOfClass:NSString.class]) return status(3);
            CFIndex caret=[edge isEqual:@"start"] ? 0 : (CFIndex)value.length;
            range=CFRangeMake(caret,0);
        }
        AXValueRef v=AXValueCreate(kAXValueCFRangeType,&range);
        if (!v) return status(3);
        AXError e=AXUIElementSetAttributeValue(el,kAXSelectedTextRangeAttribute,v);
        CFRelease(v);
        if (e!=kAXErrorSuccess) return axStatus(e);
        if (back) return axStatus(AXUIElementSetAttributeValue(el,kAXSelectedTextAttribute,CFSTR("")));
        return status(0);
    }
}
void rd_mac_release_field(void *field) { if (field) CFRelease(field); }

static int hidToMacKeyCode(int hid) {
    static const int letters[26] = {
        0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46,
        45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6
    };
    static const int digits[10] = { 18, 19, 20, 21, 23, 22, 26, 28, 25, 29 };
    static const int punct[18] = {
        36, 53, 51, 48, 49, 27, 24, 33, 30, 42, 42, 41, 39, 50, 43, 47, 44, 57
    };
    static const int fkeys[12] = { 122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111 };
    if (hid >= 4 && hid <= 29) return letters[hid - 4];
    if (hid >= 30 && hid <= 39) return digits[hid - 30];
    if (hid >= 40 && hid <= 57) return punct[hid - 40];
    if (hid >= 58 && hid <= 69) return fkeys[hid - 58];
    switch (hid) {
    case 73: return 114; case 74: return 115; case 75: return 116; case 76: return 117;
    case 77: return 119; case 78: return 121; case 79: return 124; case 80: return 123;
    case 81: return 125; case 82: return 126; case 83: return 71;  case 84: return 75;
    case 85: return 67;  case 86: return 78;  case 87: return 69;  case 88: return 76;
    case 89: return 83;  case 90: return 84;  case 91: return 85;  case 92: return 86;
    case 93: return 87;  case 94: return 88;  case 95: return 89;  case 96: return 91;
    case 97: return 92;  case 98: return 82;  case 99: return 65;  case 100: return 10;
    case 103: return 81; case 104: return 105; case 105: return 107; case 106: return 113;
    case 107: return 106; case 108: return 64; case 109: return 79; case 110: return 80;
    case 111: return 90; case 127: return 74; case 128: return 72; case 129: return 73;
    case 133: return 95; case 135: return 94; case 137: return 93; case 144: return 104;
    case 145: return 102;
    case 224: return 59; case 225: return 56; case 226: return 58; case 227: return 55;
    case 228: return 62; case 229: return 60; case 230: return 61; case 231: return 54;
    default: return -1;
    }
}

static CGEventFlags cgFlagsFromMask(unsigned int mask) {
    CGEventFlags flags = 0;
    if (mask & 1u) flags |= kCGEventFlagMaskShift;
    if (mask & 2u) flags |= kCGEventFlagMaskControl;
    if (mask & 4u) flags |= kCGEventFlagMaskAlternate;
    if (mask & 8u) flags |= kCGEventFlagMaskCommand;
    return flags;
}

static void postMarkedEvent(CGEventRef ev) {
    if (!ev) return;
    CGEventSetIntegerValueField(ev, kCGEventSourceUserData, 0x5244494eLL);
    CGEventPost(kCGHIDEventTap, ev);
    CFRelease(ev);
}

// Keyboard events must never reach whatever application happens to be
// frontmost, so they are delivered to the verified target process only.
static void postMarkedEventToPid(pid_t pid, CGEventRef ev) {
    if (!ev) return;
    CGEventSetIntegerValueField(ev, kCGEventSourceUserData, 0x5244494eLL);
    CGEventPostToPid(pid, ev);
    CFRelease(ev);
}

// This is the native foreground route, not the opt-in AX background route.
static BOOL isVisibleShareableTarget(NSDictionary *row, pid_t pid) {
    NSNumber *sharing = row[(id)kCGWindowSharingState];
    return row && owner(row) == pid && [row[(id)kCGWindowIsOnscreen] boolValue] &&
           [sharing isKindOfClass:NSNumber.class] && sharing.intValue != kCGWindowSharingNone;
}

static BOOL exactTargetIsAtPoint(CGWindowID wid, pid_t pid, CGPoint point) {
    // WindowServer returns the on-screen list from front to back. A sibling
    // window, menu or other visible overlay is not the leased window.
    NSArray *rows = CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID));
    for (NSDictionary *row in rows) {
        NSNumber *alpha = row[(id)kCGWindowAlpha];
        if (alpha && alpha.doubleValue <= 0.0) continue;
        // Non-window layers (Dock, menu bar, tooltips, IME candidates) publish
        // screen-sized bounds but never take a click at that point.
        if (!isWindow(row)) continue;
        if (!CGRectContainsPoint(rectFor(row), point)) continue;
        return windowID(row) == wid && isVisibleShareableTarget(row, pid);
    }
    return NO;
}

// Non-window layers may use desktop-sized CG bounds. Confirm the actual
// accessible hit belongs to the exact leased window before a click. A failed
// AX query or a same-process overlay does not authorize delivery.
static BOOL leasedWindowOwnsAxHit(CGWindowID wid, pid_t pid, CGPoint point) {
    NSArray *rows = cgRows();
    NSDictionary *row = findWindow(rows, wid);
    if (!isVisibleShareableTarget(row, pid) || !CGRectContainsPoint(rectFor(row), point))
        return NO;
    id app = axApp(pid);
    id target = app ? resolveAX(row, rows, axWindowSnapshot(app, pid)) : nil;
    if (!target) return NO;
    AXUIElementRef system = AXUIElementCreateSystemWide();
    if (!system) return NO;
    AXUIElementRef element = NULL;
    AXError result = AXUIElementCopyElementAtPosition(system, (float)point.x, (float)point.y, &element);
    CFRelease(system);
    if (result != kAXErrorSuccess || !element) {
        if (element) CFRelease(element);
        return NO;
    }
    pid_t actual = 0;
    BOOL sameProcess = AXUIElementGetPid(element, &actual) == kAXErrorSuccess && actual == pid;
    id hit = CFBridgingRelease(element);
    return sameProcess && axFieldBelongsToWindow(hit, target);
}

static NSDictionary *ensureTargetWindowFocused(CGWindowID wid, pid_t pid, NSArray *cg, NSDictionary *row) {
    id app = axApp(pid);
    id win = app ? resolveAX(row, cg, axWindowSnapshot(app, pid)) : nil;
    // PID alone is not sufficient: a sibling window can contain other data.
    if (!win) return nil;

    BOOL minimized = [axGet(win, kAXMinimizedAttribute) boolValue];
    pid_t front = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
    // Accessibility focus is the binding that matters: the host may be unable to
    // keep the target frontmost while the local user keeps working.
    if (!minimized && [axGet(app, kAXFocusedWindowAttribute) isEqual:win] &&
        isVisibleShareableTarget(row, pid)) {
        return row;
    }
    AXUIElementRef ax = (__bridge AXUIElementRef)win;
    if (minimized)
        AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute, kCFBooleanFalse);
    if (front != pid) {
        NSRunningApplication *running =
            [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [running activateWithOptions:NSApplicationActivateIgnoringOtherApps];
#pragma clang diagnostic pop
    }

    BOOL attemptedRaise = NO;
    BOOL attemptedActivate = front == pid;
    // Activation of a background application is asynchronous and routinely
    // takes longer than a single short poll on a busy host.
    double deadline = NSProcessInfo.processInfo.systemUptime + 0.8;
    for (int i = 0; i < 80 && NSProcessInfo.processInfo.systemUptime < deadline; ++i) {
        pid_t current = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
        if (current != pid && (!attemptedActivate || i % 15 == 0)) {
            NSRunningApplication *running =
                [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            [running activateWithOptions:NSApplicationActivateIgnoringOtherApps];
#pragma clang diagnostic pop
            attemptedActivate = YES;
        }
        if (current == pid && !attemptedRaise) {
            // Activating an application can select its default window.
            // Raise only the previously verified target after activation.
            AXUIElementPerformAction(ax, kAXRaiseAction);
            if (axSettable(win, kAXMainAttribute))
                AXUIElementSetAttributeValue(ax, kAXMainAttribute, kCFBooleanTrue);
            if (axSettable(win, kAXFocusedAttribute))
                AXUIElementSetAttributeValue(ax, kAXFocusedAttribute, kCFBooleanTrue);
            attemptedRaise = YES;
        }
        if ([axGet(app, kAXFocusedWindowAttribute) isEqual:win]) {
            NSDictionary *fresh = findWindow(cgRows(), wid);
            if (isVisibleShareableTarget(fresh, pid))
                return fresh;
        }
        [NSThread sleepForTimeInterval:0.01];
    }
    return nil;
}

// Fixed messages only. Never emit input data, coordinates, window IDs,
// application names or session material into the unified system log.
typedef enum {
    RdTraceHostPermission, RdTraceClickReceived, RdTraceTextReceived,
    RdTraceKeyReceived, RdTraceFocusFailed, RdTraceClickObscured, RdTraceCount
} RdInputTrace;

static void traceMacInput(RdInputTrace phase) {
    static _Atomic uint64_t recent[RdTraceCount];
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t last = atomic_load_explicit(&recent[phase], memory_order_relaxed);
    if ((last && (now <= last || now - last < 1000000000ULL)) ||
        !atomic_compare_exchange_strong_explicit(&recent[phase], &last, now,
                                                 memory_order_relaxed,
                                                 memory_order_relaxed))
        return;
    static os_log_t logger;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        logger = os_log_create("tech.zmns.kiteclef", "seamless-input");
    });
    switch (phase) {
        case RdTraceHostPermission: os_log(logger, "input rejected: system permission missing"); break;
        case RdTraceClickReceived: os_log(logger, "click reached host input"); break;
        case RdTraceTextReceived: os_log(logger, "text event reached host input"); break;
        case RdTraceKeyReceived: os_log(logger, "key event reached host input"); break;
        case RdTraceFocusFailed: os_log(logger, "input rejected: target focus unconfirmed"); break;
        case RdTraceClickObscured: os_log(logger, "click rejected: target did not own hit point"); break;
        case RdTraceCount: break;
    }
}

RdMacResult rd_mac_window_input(uint32_t wid, int32_t pid, const char *json) {
    @autoreleasepool {
        if (!json) return status(3);
        if (!AXIsProcessTrusted() || !CGPreflightPostEventAccess()) {
            traceMacInput(RdTraceHostPermission);
            return status(2);
        }
        NSDictionary *event = [NSJSONSerialization
            JSONObjectWithData:[NSData dataWithBytes:json length:strlen(json)]
                       options:0
                         error:NULL];
        if (![event isKindOfClass:NSDictionary.class]) return status(3);
        NSString *kind = event[@"kind"];
        if (![kind isKindOfClass:NSString.class]) return status(3);

        NSArray *cg = cgRows();
        NSDictionary *row = findWindow(cg, wid);
        if (!row || owner(row) != pid ||
            [row[(id)kCGWindowSharingState] intValue] == kCGWindowSharingNone) {
            return status(1);
        }

        BOOL isMouseDown = [kind isEqualToString:@"mouse_down"];
        BOOL isMouseUp = [kind isEqualToString:@"mouse_up"];
        BOOL isMouseDrag = [kind isEqualToString:@"mouse_drag"];
        BOOL isMouseMove = [kind isEqualToString:@"mouse_move"];
        BOOL isScroll = [kind isEqualToString:@"scroll"];
        BOOL isKey = [kind isEqualToString:@"key"];
        BOOL isText = [kind isEqualToString:@"text"];
        if (!isMouseDown && !isMouseUp && !isMouseDrag && !isMouseMove && !isScroll && !isKey && !isText) {
            return status(3);
        }

        if (isMouseDown || isText || (isKey && [event[@"down"] boolValue])) {
            traceMacInput(isMouseDown ? RdTraceClickReceived :
                          (isText ? RdTraceTextReceived : RdTraceKeyReceived));
            NSDictionary *focused = ensureTargetWindowFocused(wid, pid, cg, row);
            if (focused) {
                row = focused;
            } else if (!isMouseDown) {
                // Keys and text would otherwise land on whatever is frontmost.
                traceMacInput(RdTraceFocusFailed);
                return failed(@"Selected window did not receive focus");
            }
            // An unconfirmed click still stays bound to the leased window: the
            // hit test below refuses any point the target does not own, and the
            // click itself activates the window it lands on.
        }

        CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStatePrivate);
        if (!source) return failed(@"Cannot create CGEventSource");

        if (isMouseDown || isMouseUp || isMouseDrag || isMouseMove || isScroll) {
            CGRect live = rectFor(row);
            if (live.size.width < 1 || live.size.height < 1) {
                CFRelease(source);
                return status(1);
            }
            double nx = fmax(0.0, fmin(1.0, [event[@"nx"] doubleValue]));
            double ny = fmax(0.0, fmin(1.0, [event[@"ny"] doubleValue]));
            double maxX = live.size.width > 1.0 ? live.size.width - 1.0 : 0.0;
            double maxY = live.size.height > 1.0 ? live.size.height - 1.0 : 0.0;
            CGPoint pt = CGPointMake(live.origin.x + nx * maxX, live.origin.y + ny * maxY);
            if (isMouseDown &&
                (!leasedWindowOwnsAxHit(wid, pid, pt) || !exactTargetIsAtPoint(wid, pid, pt))) {
                CFRelease(source);
                traceMacInput(RdTraceClickObscured);
                return failed(@"Selected window is not at the click point");
            }

            if (isScroll) {
                CGEventRef move = CGEventCreateMouseEvent(source, kCGEventMouseMoved, pt, kCGMouseButtonLeft);
                postMarkedEvent(move);
                BOOL precise = [event[@"precise"] boolValue];
                int32_t dy = (int32_t)llround([event[@"dy"] doubleValue]);
                int32_t dx = (int32_t)llround([event[@"dx"] doubleValue]);
                CGEventRef wheel = CGEventCreateScrollWheelEvent(
                    source, precise ? kCGScrollEventUnitPixel : kCGScrollEventUnitLine, 2, dy, dx);
                postMarkedEvent(wheel);
            } else if (isMouseMove) {
                CGEventRef move = CGEventCreateMouseEvent(source, kCGEventMouseMoved, pt, kCGMouseButtonLeft);
                postMarkedEvent(move);
            } else {
                NSString *btn = event[@"button"];
                CGMouseButton button = kCGMouseButtonLeft;
                CGEventType evType = kCGEventLeftMouseDown;
                if ([btn isEqualToString:@"right"]) {
                    button = kCGMouseButtonRight;
                    evType = isMouseDown ? kCGEventRightMouseDown
                           : isMouseDrag ? kCGEventRightMouseDragged
                                         : kCGEventRightMouseUp;
                } else if ([btn isEqualToString:@"middle"]) {
                    button = kCGMouseButtonCenter;
                    evType = isMouseDown ? kCGEventOtherMouseDown
                           : isMouseDrag ? kCGEventOtherMouseDragged
                                         : kCGEventOtherMouseUp;
                } else {
                    button = kCGMouseButtonLeft;
                    evType = isMouseDown ? kCGEventLeftMouseDown
                           : isMouseDrag ? kCGEventLeftMouseDragged
                                         : kCGEventLeftMouseUp;
                }
                CGEventRef ev = CGEventCreateMouseEvent(source, evType, pt, button);
                if (ev && (isMouseDown || isMouseUp)) {
                    int64_t clicks = [event[@"clicks"] longLongValue];
                    if (clicks < 1) clicks = 1;
                    CGEventSetIntegerValueField(ev, kCGMouseEventClickState, clicks);
                }
                postMarkedEvent(ev);
            }
            CFRelease(source);
            return status(0);
        }

        if (isKey) {
            int hid = [event[@"hid"] intValue];
            int code = hidToMacKeyCode(hid);
            if (code < 0) {
                CFRelease(source);
                return status(3);
            }
            BOOL down = [event[@"down"] boolValue];
            unsigned int mods = [event[@"modifiers"] unsignedIntValue];
            CGEventRef ev = CGEventCreateKeyboardEvent(source, (CGKeyCode)code, down);
            if (ev) {
                if (hid >= 224 && hid <= 231) {
                    CGEventSetType(ev, kCGEventFlagsChanged);
                }
                CGEventSetFlags(ev, cgFlagsFromMask(mods));
            }
            postMarkedEventToPid(pid, ev);
            CFRelease(source);
            return status(0);
        }

        if (isText) {
            NSString *text = event[@"text"];
            if (![text isKindOfClass:NSString.class] || !text.length) {
                CFRelease(source);
                return status(3);
            }
            NSUInteger total = text.length;
            NSUInteger offset = 0;
            UniChar buf[16];
            while (offset < total) {
                NSUInteger chunk = MIN((NSUInteger)16, total - offset);
                [text getCharacters:buf range:NSMakeRange(offset, chunk)];
                CGEventRef down = CGEventCreateKeyboardEvent(source, 0, true);
                if (down) {
                    CGEventSetFlags(down, 0);
                    CGEventKeyboardSetUnicodeString(down, chunk, buf);
                }
                postMarkedEventToPid(pid, down);
                CGEventRef up = CGEventCreateKeyboardEvent(source, 0, false);
                if (up) {
                    CGEventSetFlags(up, 0);
                    CGEventKeyboardSetUnicodeString(up, chunk, buf);
                }
                postMarkedEventToPid(pid, up);
                offset += chunk;
            }
            CFRelease(source);
            return status(0);
        }

        CFRelease(source);
        return status(3);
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
    // Cap ultra-large 4K/5K Retina windows below the JPEG transport pixel budget
    // so maximizing a window on a high-DPI display never drops the attachment.
    if (width * height > 8.0 * 1024.0 * 1024.0) {
        double shrink = sqrt((8.0 * 1024.0 * 1024.0) / (width * height));
        width = fmax(1.0, floor(width * shrink));
        height = fmax(1.0, floor(height * shrink));
    }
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

// Best-effort Dock tile badge, not a notification or unread-message API.
// Never read status on an unmatched tile or access Notification Center.
int32_t rd_mac_dock_count(uint32_t pid, const char *expected) {
    @autoreleasepool {
        if (!AXIsProcessTrusted() || !expected || !pid) return -1;
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        NSString *bundle = [NSString stringWithUTF8String:expected];
        NSURL *target = app.bundleURL.URLByStandardizingPath;
        if (!bundle.length || ![app.bundleIdentifier isEqualToString:bundle] || !target.isFileURL)
            return -1;
        NSRunningApplication *dock = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.dock"].firstObject;
        if (!dock) return -1;
        id root = axApp(dock.processIdentifier);
        if (!root) return -1;
        AXUIElementSetMessagingTimeout((__bridge AXUIElementRef)root, 0.04f);
        const double deadline = NSProcessInfo.processInfo.systemUptime + 0.16;
        NSArray *lists = axGet(root, kAXChildrenAttribute);
        if (![lists isKindOfClass:NSArray.class] || lists.count > 8) return -1;
        for (id list in lists) {
            if (NSProcessInfo.processInfo.systemUptime > deadline) return -1;
            if (![axGet(list, kAXRoleAttribute) isEqual:@"AXList"]) continue;
            NSArray *tiles = axGet(list, kAXChildrenAttribute);
            if (![tiles isKindOfClass:NSArray.class] || tiles.count > 128) return -1;
            for (id tile in tiles) {
                if (NSProcessInfo.processInfo.systemUptime > deadline) return -1;
                id value = axGet(tile, kAXURLAttribute);
                if (![value isKindOfClass:NSURL.class] ||
                    ![[value URLByStandardizingPath] isEqual:target])
                    continue;
                id label = axGet(tile, CFSTR("AXStatusLabel"));
                if (![label isKindOfClass:NSString.class] ||
                    [label length] == 0 || [label length] > 5)
                    return -1;
                unsigned count = 0;
                for (NSUInteger i = 0; i < [label length]; i++) {
                    unichar c = [label characterAtIndex:i];
                    if (c < '0' || c > '9') return -1;
                    count = count * 10 + c - '0';
                }
                return (int32_t)count;
            }
        }
        return -1;
    }
}
