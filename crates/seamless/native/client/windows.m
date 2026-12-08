#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct { int32_t x,y; uint32_t w,h; } RDClientBounds;
typedef struct { RDClientBounds bounds; uint32_t flags; } RDClientEvents;
enum { Geom=1, Focus=2, Mini=4, Close=8 };
static CGFloat screenTop(void) { NSScreen *s=NSScreen.screens.firstObject; return s ? NSMaxY(s.frame):0; }
static NSRect rectFromBounds(RDClientBounds b) {
    return NSMakeRect(b.x,screenTop()-b.y-b.h,b.w,b.h);
}
static RDClientBounds boundsFromRect(NSRect r) {
    return (RDClientBounds){(int32_t)lrint(NSMinX(r)),(int32_t)lrint(screenTop()-NSMaxY(r)),
        (uint32_t)lrint(NSWidth(r)),(uint32_t)lrint(NSHeight(r))};
}
static NSString *RDPlainText(id s) {
    return [s isKindOfClass:NSAttributedString.class] ? [s string] : s;
}

static int macKeyCodeToHid(uint16_t code) {
    switch (code) {
    case 0: return 4; case 11: return 5; case 8: return 6; case 2: return 7;
    case 14: return 8; case 3: return 9; case 5: return 10; case 4: return 11;
    case 34: return 12; case 38: return 13; case 40: return 14; case 37: return 15;
    case 46: return 16; case 45: return 17; case 31: return 18; case 35: return 19;
    case 12: return 20; case 15: return 21; case 1: return 22; case 17: return 23;
    case 32: return 24; case 9: return 25; case 13: return 26; case 7: return 27;
    case 16: return 28; case 6: return 29;
    case 18: return 30; case 19: return 31; case 20: return 32; case 21: return 33;
    case 23: return 34; case 22: return 35; case 26: return 36; case 28: return 37;
    case 25: return 38; case 29: return 39;
    case 36: return 40; case 53: return 41; case 51: return 42; case 48: return 43;
    case 49: return 44; case 27: return 45; case 24: return 46; case 33: return 47;
    case 30: return 48; case 42: return 49; case 41: return 51; case 39: return 52;
    case 50: return 53; case 43: return 54; case 47: return 55; case 44: return 56;
    case 57: return 57;
    case 122: return 58; case 120: return 59; case 99: return 60; case 118: return 61;
    case 96: return 62; case 97: return 63; case 98: return 64; case 100: return 65;
    case 101: return 66; case 109: return 67; case 103: return 68; case 111: return 69;
    case 114: return 73; case 115: return 74; case 116: return 75; case 117: return 76;
    case 119: return 77; case 121: return 78; case 124: return 79; case 123: return 80;
    case 125: return 81; case 126: return 82;
    case 71: return 83; case 75: return 84; case 67: return 85; case 78: return 86;
    case 69: return 87; case 76: return 88; case 83: return 89; case 84: return 90;
    case 85: return 91; case 86: return 92; case 87: return 93; case 88: return 94;
    case 89: return 95; case 91: return 96; case 92: return 97; case 82: return 98;
    case 65: return 99; case 10: return 100; case 81: return 103;
    case 59: return 224; case 56: return 225; case 58: return 226; case 55: return 227;
    case 62: return 228; case 60: return 229; case 61: return 230; case 54: return 231;
    default: return -1;
    }
}

static unsigned int macModMask(NSEventModifierFlags flags) {
    unsigned int mask = 0;
    if (flags & NSEventModifierFlagShift) mask |= 1u;
    if (flags & NSEventModifierFlagControl) mask |= 2u;
    if (flags & NSEventModifierFlagOption) mask |= 4u;
    if (flags & NSEventModifierFlagCommand) mask |= 8u;
    return mask;
}

static BOOL isDirectMacKey(uint16_t code, unsigned int mods) {
    if (mods & (2u | 8u)) return YES; // Ctrl or Cmd shortcut
    switch (code) {
    case 36: case 76: case 48: case 53: case 51: case 117: // Return, KpEnter, Tab, Esc, Backspace, Delete
    case 123: case 124: case 125: case 126: // Arrows
    case 115: case 119: case 116: case 121: case 114: // Home, End, PgUp, PgDn, Help/Insert
    case 122: case 120: case 99: case 118: case 96: case 97:
    case 98: case 100: case 101: case 109: case 103: case 111: // F1-F12
        return YES;
    default:
        return NO;
    }
}

@interface RDClientCanvas : NSView <NSTextInputClient> {
    CGImageRef _frameImage;
    NSTrackingArea *_trackingArea;
    NSMutableSet<NSNumber *> *_directKeysDown;
    BOOL _composing;
    NSRange _markedSelection;
}
- (void)replaceImage:(CGImageRef)next;
- (NSRect)imageRect;
- (void)disarmInput;
@property NSMutableArray<NSDictionary *> *events;
@property BOOL overflow; // reported once on the next drain, never silent
// Private local Finder ingestion. Ordinary event drains never contain paths.
@property NSTimeInterval localDropArmedUntil;
@property NSTimeInterval localDropExpires;
@property(copy) NSArray<NSString *> *localDroppedPaths;
- (void)armLocalFileDrop;
- (void)cancelLocalFileDrop;
@property(strong) NSAttributedString *marked;
@end
@implementation RDClientCanvas
- (void)armLocalFileDrop {
    [self cancelLocalFileDrop];
    if (!_frameImage) return;
    self.localDropArmedUntil = NSProcessInfo.processInfo.systemUptime + 15.0;
    [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
}
- (void)cancelLocalFileDrop {
    self.localDropArmedUntil = 0;
    self.localDropExpires = 0;
    self.localDroppedPaths = nil;
    [self unregisterDraggedTypes];
}
- (BOOL)isLocalFileDropPoint:(id<NSDraggingInfo>)dragging {
    if (self.localDropArmedUntil <= NSProcessInfo.processInfo.systemUptime ||
        dragging.draggingDestinationWindow != self.window || !self.window.isVisible ||
        !(dragging.draggingSourceOperationMask & NSDragOperationCopy)) return NO;
    NSPoint point = [self convertPoint:dragging.draggingLocation fromView:nil];
    return NSPointInRect(point, [self imageRect]);
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)dragging {
    return [self isLocalFileDropPoint:dragging] ? NSDragOperationCopy : NSDragOperationNone;
}
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)dragging {
    return [self draggingEntered:dragging];
}
- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)dragging {
    return [self isLocalFileDropPoint:dragging];
}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)dragging {
    if (![self isLocalFileDropPoint:dragging]) return NO;
    NSTimeInterval expires = self.localDropArmedUntil;
    [self cancelLocalFileDrop];
    NSPasteboard *paste = dragging.draggingPasteboard;
    NSUInteger count = paste.pasteboardItems.count;
    if (!count || count > 16) return NO;
    NSArray<NSURL *> *urls = [paste readObjectsForClasses:@[NSURL.class]
        options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}];
    // No promise providers, remote URLs or mixed item types.
    if (urls.count != count) return NO;
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSURL *url in urls) {
        NSString *path = url.path;
        if (!url.fileURL || (url.host.length && ![url.host isEqualToString:@"localhost"]) ||
            ![path hasPrefix:@"/"] || path.length < 2 || path.length > 1024 ||
            [path.pathComponents containsObject:@".."] ||
            [path rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
            [seen containsObject:path]) return NO;
        [seen addObject:path];
        [paths addObject:path];
    }
    self.localDropExpires = expires;
    self.localDroppedPaths = paths;
    return YES;
}
- (BOOL)isOpaque { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)becomeFirstResponder { return YES; }
- (BOOL)resignFirstResponder {
    [self disarmInput];
    return [super resignFirstResponder];
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_trackingArea) [self removeTrackingArea:_trackingArea];
    _trackingArea = [[NSTrackingArea alloc]
        initWithRect:NSZeroRect
             options:(NSTrackingMouseMoved | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect)
               owner:self
            userInfo:nil];
    [self addTrackingArea:_trackingArea];
}
- (void)enqueue:(NSDictionary *)item {
    if (!_events) _events = [NSMutableArray array];
    // Coalesce consecutive mouse_move or same-button mouse_drag events to prevent queue lag.
    if ([item[@"kind"] isEqual:@"input"] && _events.count > 0) {
        NSDictionary *ev = item[@"event"];
        NSString *evKind = ev[@"kind"];
        NSDictionary *last = _events.lastObject;
        if ([last[@"kind"] isEqual:@"input"]) {
            NSDictionary *lastEv = last[@"event"];
            if (([evKind isEqual:@"mouse_move"] && [lastEv[@"kind"] isEqual:@"mouse_move"]) ||
                ([evKind isEqual:@"mouse_drag"] && [lastEv[@"kind"] isEqual:@"mouse_drag"] &&
                 [ev[@"button"] isEqual:lastEv[@"button"]])) {
                _events[_events.count - 1] = item;
                return;
            }
        }
    }
    if (_events.count >= 128) { _overflow = YES; return; }
    [_events addObject:item];
}
- (BOOL)normalizedPoint:(NSEvent *)event clampOutside:(BOOL)clamp nx:(double *)outNx ny:(double *)outNy {
    NSRect image = self.imageRect;
    if (NSIsEmptyRect(image) || NSWidth(image) <= 0 || NSHeight(image) <= 0) return NO;
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (!clamp && !NSPointInRect(p, image)) return NO;
    double nx = (p.x - NSMinX(image)) / NSWidth(image);
    double ny = (NSMaxY(image) - p.y) / NSHeight(image);
    *outNx = fmax(0.0, fmin(1.0, nx));
    *outNy = fmax(0.0, fmin(1.0, ny));
    return YES;
}
- (void)activateForInput {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [NSApp activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
    [self.window makeKeyAndOrderFront:nil];
    [self.window makeFirstResponder:self];
}
- (void)emitMouse:(NSString *)kind event:(NSEvent *)event button:(NSString *)button clampOutside:(BOOL)clamp {
    double nx = 0, ny = 0;
    if (![self normalizedPoint:event clampOutside:clamp nx:&nx ny:&ny]) return;
    NSMutableDictionary *ev = [@{@"kind": kind, @"nx": @(nx), @"ny": @(ny)} mutableCopy];
    if (button) ev[@"button"] = button;
    if ([kind isEqual:@"mouse_down"] || [kind isEqual:@"mouse_up"]) {
        NSInteger clicks = MAX((NSInteger)1, MIN((NSInteger)8, event.clickCount));
        ev[@"clicks"] = @(clicks);
    }
    [self enqueue:@{@"kind": @"input", @"event": ev}];
}
- (void)mouseDown:(NSEvent *)event {
    [self activateForInput];
    self.marked = nil;
    _composing = NO;
    [self emitMouse:@"mouse_down" event:event button:@"left" clampOutside:NO];
}
- (void)mouseUp:(NSEvent *)event {
    [self emitMouse:@"mouse_up" event:event button:@"left" clampOutside:YES];
}
- (void)mouseDragged:(NSEvent *)event {
    [self emitMouse:@"mouse_drag" event:event button:@"left" clampOutside:YES];
}
- (void)rightMouseDown:(NSEvent *)event {
    [self activateForInput];
    self.marked = nil;
    _composing = NO;
    [self emitMouse:@"mouse_down" event:event button:@"right" clampOutside:NO];
}
- (void)rightMouseUp:(NSEvent *)event {
    [self emitMouse:@"mouse_up" event:event button:@"right" clampOutside:YES];
}
- (void)rightMouseDragged:(NSEvent *)event {
    [self emitMouse:@"mouse_drag" event:event button:@"right" clampOutside:YES];
}
- (void)otherMouseDown:(NSEvent *)event {
    if (event.buttonNumber != 2) return;
    [self activateForInput];
    [self emitMouse:@"mouse_down" event:event button:@"middle" clampOutside:NO];
}
- (void)otherMouseUp:(NSEvent *)event {
    if (event.buttonNumber != 2) return;
    [self emitMouse:@"mouse_up" event:event button:@"middle" clampOutside:YES];
}
- (void)otherMouseDragged:(NSEvent *)event {
    if (event.buttonNumber != 2) return;
    [self emitMouse:@"mouse_drag" event:event button:@"middle" clampOutside:YES];
}
- (void)mouseMoved:(NSEvent *)event {
    [self emitMouse:@"mouse_move" event:event button:nil clampOutside:NO];
}
- (void)scrollWheel:(NSEvent *)event {
    double nx = 0, ny = 0;
    if (![self normalizedPoint:event clampOutside:NO nx:&nx ny:&ny]) return;
    double dx = event.scrollingDeltaX;
    double dy = event.scrollingDeltaY;
    if (dx == 0 && dy == 0) return;
    dx = fmax(-2000.0, fmin(2000.0, dx));
    dy = fmax(-2000.0, fmin(2000.0, dy));
    [self enqueue:@{@"kind": @"input", @"event": @{
        @"kind": @"scroll",
        @"nx": @(nx), @"ny": @(ny),
        @"dx": @(dx), @"dy": @(dy),
        @"precise": @(event.hasPreciseScrollingDeltas)
    }}];
}
- (void)disarmInput {
    BOOL hadMarkedText = _composing || self.hasMarkedText;
    _composing = NO;
    self.marked = nil;
    if (hadMarkedText) [self.inputContext discardMarkedText];
    if (_directKeysDown.count > 0) {
        for (NSNumber *n in _directKeysDown) {
            int hid = macKeyCodeToHid(n.unsignedShortValue);
            if (hid >= 4) {
                [self enqueue:@{@"kind": @"input", @"event": @{
                    @"kind": @"key", @"hid": @(hid), @"down": @NO, @"modifiers": @(0)
                }}];
            }
        }
        [_directKeysDown removeAllObjects];
    }
    [self setNeedsDisplay:YES];
}
- (BOOL)sendDirectKey:(NSEvent *)event down:(BOOL)down {
    int hid = macKeyCodeToHid(event.keyCode);
    if (hid < 4) return NO;
    unsigned int mods = macModMask(event.modifierFlags);
    if (!_directKeysDown) _directKeysDown = [NSMutableSet set];
    if (down) [_directKeysDown addObject:@(event.keyCode)];
    else [_directKeysDown removeObject:@(event.keyCode)];
    [self enqueue:@{@"kind": @"input", @"event": @{
        @"kind": @"key", @"hid": @(hid), @"down": @(down), @"modifiers": @(mods)
    }}];
    return YES;
}
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if (!self.window.isKeyWindow || self.window.firstResponder != self)
        return [super performKeyEquivalent:event];
    if (_composing || self.hasMarkedText) {
        [self interpretKeyEvents:@[event]];
        return YES;
    }
    unsigned int mods = macModMask(event.modifierFlags);
    if (mods & (2u | 8u)) {
        if ([self sendDirectKey:event down:YES]) return YES;
    }
    return [super performKeyEquivalent:event];
}
- (void)keyDown:(NSEvent *)event {
    if (_composing || self.hasMarkedText) {
        [self interpretKeyEvents:@[event]];
        return;
    }
    unsigned int mods = macModMask(event.modifierFlags);
    if (isDirectMacKey(event.keyCode, mods)) {
        if ([self sendDirectKey:event down:YES]) return;
    }
    [self interpretKeyEvents:@[event]];
}
- (void)keyUp:(NSEvent *)event {
    if ([_directKeysDown containsObject:@(event.keyCode)]) {
        [self sendDirectKey:event down:NO];
        return;
    }
    [super keyUp:event];
}
- (void)insertText:(id)string replacementRange:(NSRange)replacementRange {
    _composing = NO;
    self.marked = nil;
    [self setNeedsDisplay:YES];
    NSString *text = RDPlainText(string);
    if (text.length && self.window.isKeyWindow && self.window.firstResponder == self) {
        [self enqueue:@{@"kind": @"input", @"event": @{@"kind": @"text", @"text": text}}];
    }
}
- (void)doCommandBySelector:(SEL)selector {
    // Candidate navigation/confirmation belongs to the local input method.
    if (_composing || self.hasMarkedText) return;
    int hid = -1;
    if (selector == @selector(deleteBackward:)) hid = 42;
    else if (selector == @selector(deleteForward:)) hid = 76;
    else if (selector == @selector(insertNewline:) || selector == @selector(insertLineBreak:)) hid = 40;
    else if (selector == @selector(insertTab:)) hid = 43;
    else if (selector == @selector(cancelOperation:)) hid = 41;
    else if (selector == @selector(moveLeft:)) hid = 80;
    else if (selector == @selector(moveRight:)) hid = 79;
    else if (selector == @selector(moveUp:)) hid = 82;
    else if (selector == @selector(moveDown:)) hid = 81;
    else if (selector == @selector(moveToBeginningOfLine:) || selector == @selector(moveToBeginningOfParagraph:)) hid = 74;
    else if (selector == @selector(moveToEndOfLine:) || selector == @selector(moveToEndOfParagraph:)) hid = 77;
    if (hid >= 4) {
        [self enqueue:@{@"kind": @"input", @"event": @{@"kind": @"key", @"hid": @(hid), @"down": @YES, @"modifiers": @(0)}}];
        [self enqueue:@{@"kind": @"input", @"event": @{@"kind": @"key", @"hid": @(hid), @"down": @NO, @"modifiers": @(0)}}];
        return;
    }
    [super doCommandBySelector:selector];
}
- (void)setMarkedText:(id)string selectedRange:(NSRange)selectedRange replacementRange:(NSRange)replacementRange {
    if (!self.window.isKeyWindow || self.window.firstResponder != self) return;
    NSString *plain = RDPlainText(string);
    _composing = plain.length > 0;
    self.marked = _composing ? [[NSAttributedString alloc] initWithString:plain] : nil;
    NSUInteger start = selectedRange.location == NSNotFound ? plain.length : MIN(plain.length, selectedRange.location);
    _markedSelection = NSMakeRange(start, MIN(selectedRange.length, plain.length - start));
    [self setNeedsDisplay:YES];
}
- (void)unmarkText {
    _composing = NO;
    self.marked = nil;
    [self setNeedsDisplay:YES];
}
- (BOOL)hasMarkedText { return self.marked.length > 0; }
- (NSRange)markedRange { return self.marked ? NSMakeRange(0,self.marked.length) : NSMakeRange(NSNotFound,0); }
- (NSRange)selectedRange { return self.hasMarkedText ? _markedSelection : NSMakeRange(NSNotFound,0); }
- (NSArray<NSString *> *)validAttributesForMarkedText { return @[]; }
- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    NSAttributedString *s = self.marked;
    NSRange clamped = s ? NSIntersectionRange(range,NSMakeRange(0,s.length)) : NSMakeRange(0,0);
    if (actualRange) *actualRange = clamped;
    return clamped.length ? [s attributedSubstringFromRange:clamped] : [NSAttributedString new];
}
- (NSUInteger)characterIndexForPoint:(NSPoint)point { return 0; }
- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    if (actualRange) *actualRange = range;
    NSRect local = [self convertRect:NSMakeRect(NSMinX(self.bounds)+8,NSMinY(self.bounds)+8,1,1) toView:nil];
    return [self.window convertRectToScreen:local];
}
- (void)replaceImage:(CGImageRef)next {
    if (_frameImage) CGImageRelease(_frameImage);
    _frameImage=next;
    [self setNeedsDisplay:YES];
}
- (void)dealloc { if (_frameImage) CGImageRelease(_frameImage); }
- (NSRect)imageRect {
    if (!_frameImage) return NSZeroRect;
    CGFloat w=CGImageGetWidth(_frameImage),h=CGImageGetHeight(_frameImage);
    CGFloat scale=MIN(NSWidth(self.bounds)/w,NSHeight(self.bounds)/h);
    CGFloat newW=w*scale,newH=h*scale;
    return NSMakeRect((NSWidth(self.bounds)-newW)/2,(NSHeight(self.bounds)-newH)/2,newW,newH);
}
- (void)drawRect:(NSRect)dirty {
    [[NSColor windowBackgroundColor] setFill]; NSRectFill(dirty);
    if (_frameImage) {
        CGContextRef ctx=NSGraphicsContext.currentContext.CGContext;
        CGContextSetInterpolationQuality(ctx,kCGInterpolationHigh);
        CGContextDrawImage(ctx,NSRectToCGRect(self.imageRect),_frameImage);
    }
    if (self.marked.length) {
        NSDictionary *attrs=@{NSForegroundColorAttributeName:NSColor.whiteColor,
            NSBackgroundColorAttributeName:[NSColor.systemBlueColor colorWithAlphaComponent:.75],
            NSFontAttributeName:[NSFont systemFontOfSize:14]};
        [self.marked.string drawAtPoint:NSMakePoint(NSMinX(self.bounds)+8,NSMinY(self.bounds)+8) withAttributes:attrs];
    }
}
@end

// All operations run on the AppKit thread. Closing one surface can focus a sibling.
static NSUInteger remoteDepth=0;
@interface RDClientSurface : NSObject <NSWindowDelegate>
@property(strong) NSWindow *window;
@property(strong) RDClientCanvas *canvas;

@property BOOL closable;
@property uint32_t flags;
@property RDClientBounds newest;
@property RDClientBounds remoteBounds;
@property RDClientBounds previousFrame;
@property uint32_t remoteState;
@end
// Only the local proxy for this device/application receives the Dock reopen.
// A weak reference cannot keep a detached window alive or open another proxy.
static __weak NSWindow *rdLastProxyKeyWindow;
@implementation RDClientSurface
- (void)changedGeometry {
    if (!remoteDepth && !_window.miniaturized) {
        RDClientBounds actual=boundsFromRect(_window.frame);
        if (memcmp(&actual,&_previousFrame,sizeof(actual))!=0) { _newest=actual; _flags|=Geom; }
        _previousFrame=actual;
    }
}
- (void)windowDidMove:(NSNotification *)note { [self changedGeometry]; }
- (void)windowDidResize:(NSNotification *)note { [self changedGeometry]; }
- (void)windowDidEndLiveResize:(NSNotification *)note { [self changedGeometry]; }
- (void)windowDidBecomeKey:(NSNotification *)note {
    if (getenv("KITECLEF_NATIVE_APP_ID")) rdLastProxyKeyWindow = self.window;
    if (!remoteDepth) _flags|=Focus;
}
- (void)windowDidResignKey:(NSNotification *)note { if (!remoteDepth) [self.canvas disarmInput]; }
- (void)windowWillMiniaturize:(NSNotification *)note { if (!remoteDepth) { _flags|=Mini; [self.canvas disarmInput]; } }
- (BOOL)windowShouldClose:(NSWindow *)sender {
    if (!remoteDepth && _closable) _flags|=Close;
    return NO;
}
@end

static BOOL rdIsDockReopenCandidate(NSWindow *window) {
    return window &&
        [window.delegate isKindOfClass:RDClientSurface.class] &&
        [window.contentView isKindOfClass:RDClientCanvas.class] &&
        (window.visible || window.miniaturized);
}

@interface RDClientProxyDelegate : NSObject <NSApplicationDelegate>
@end
@implementation RDClientProxyDelegate
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible {
    // Let AppKit handle the ordinary case, including bringing forward a window
    // that was merely covered. Only unminimize when the proxy is all minimized.
    if (visible) return YES;
    NSWindow *target = rdLastProxyKeyWindow;
    if (!rdIsDockReopenCandidate(target) || !target.miniaturized) {
        target = nil;
        for (NSWindow *window in app.windows) {
            if (!rdIsDockReopenCandidate(window) || !window.miniaturized) continue;
            // No prior selection and more than one candidate: don't guess.
            if (target) return YES;
            target = window;
        }
    }
    if (!target) return YES;
    [target deminiaturize:nil];
    [target makeKeyAndOrderFront:nil];
    return NO;
}
@end
static RDClientProxyDelegate *rdProxyDelegate;

// Promote only a locally materialized Kiteclef app proxy. A regular GUI
// process has its own Dock and application-switcher entry, unlike Accessory.
static bool rdPrepareProxyApp(void) {
    const char *requested = getenv("KITECLEF_NATIVE_APP_ID");
    if (!requested) return true; // Native library and tests retain Accessory.
    NSString *appID = [NSString stringWithUTF8String:requested];
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier;
    NSString *prefix = @"dev.kiteclef.seamless-window.";
    if (![appID hasPrefix:prefix] || ![appID isEqualToString:bundleID] ||
        appID.length != prefix.length + 32) return false;
    for (NSUInteger i=prefix.length;i<appID.length;i++) {
        unichar c=[appID characterAtIndex:i];
        if (!((c>='0'&&c<='9') || (c>='a'&&c<='f'))) return false;
    }
    if (NSApp.activationPolicy != NSApplicationActivationPolicyRegular) {
        if (![NSApp setActivationPolicy:NSApplicationActivationPolicyRegular]) return false;
        // Static locally drawn proxy icon, not an icon supplied by a peer.
        NSImage *icon=[NSImage imageWithSize:NSMakeSize(128,128) flipped:NO drawingHandler:^BOOL(NSRect rect) {
            (void)rect;
            [[NSColor colorWithSRGBRed:.69 green:.14 blue:.11 alpha:1] setFill];
            [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(10,10,108,108)
                                             xRadius:24 yRadius:24] fill];
            [[NSColor colorWithWhite:1 alpha:.97] setStroke];
            NSBezierPath *screen=[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(31,49,66,40)
                                                                 xRadius:7 yRadius:7];
            screen.lineWidth=5; [screen stroke];
            NSBezierPath *foot=[NSBezierPath bezierPath];
            foot.lineWidth=5; foot.lineCapStyle=NSRoundLineCapStyle;
            [foot moveToPoint:NSMakePoint(64,49)]; [foot lineToPoint:NSMakePoint(64,36)];
            [foot moveToPoint:NSMakePoint(51,36)]; [foot lineToPoint:NSMakePoint(77,36)];
            [foot stroke];
            return YES;
        }];
        NSApp.applicationIconImage=icon;
        if (!NSApp.delegate) {
            rdProxyDelegate = [RDClientProxyDelegate new];
            NSApp.delegate = rdProxyDelegate;
        }
        [NSApp finishLaunching];
    }
    return true;
}

bool rd_client_mac_ready(void) {
    if (!NSThread.isMainThread) return false;
    [NSApplication sharedApplication];
    if (!rdPrepareProxyApp()) return false;
    if (NSApp.activationPolicy == NSApplicationActivationPolicyProhibited) {
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    }
    return NSApp!=nil;
}
void rd_client_mac_set_dock_badge(uint32_t count) {
    if (!NSThread.isMainThread || NSApp.activationPolicy != NSApplicationActivationPolicyRegular ||
        !getenv("KITECLEF_NATIVE_APP_ID")) return;
    NSApp.dockTile.badgeLabel = count == 0 ? nil : [NSString stringWithFormat:@"%u", count];
}
void rd_client_mac_pump(void) {
    if (NSApp.isRunning) return; // The embedding application already pumps AppKit.
    @autoreleasepool {
        for (NSUInteger i=0;i<64;i++) {
            NSEvent *e=[NSApp nextEventMatchingMask:NSEventMaskAny untilDate:[NSDate distantPast]
                inMode:NSDefaultRunLoopMode dequeue:YES];
            if (!e) break;
            [NSApp sendEvent:e];
        }
        [NSApp updateWindows];
    }
}

static void update(RDClientSurface *v,const char *title,RDClientBounds b,uint32_t state,bool closable,BOOL first){
    NSWindow *w=v.window;
    remoteDepth++;
    @try {
        w.title=[NSString stringWithUTF8String:title];
        v.closable=closable;
        [[w standardWindowButton:NSWindowCloseButton] setEnabled:closable];
        BOOL stateChanged=first||v.remoteState!=state;
        RDClientBounds previous=v.remoteBounds;
        BOOL boundsChanged=first||memcmp(&b,&previous,sizeof(b))!=0;
        if (stateChanged && state!=1 && w.miniaturized) [w deminiaturize:nil];
        if (stateChanged && state==0 && w.zoomed) [w zoom:nil];
        BOOL localGeometry = !first && (w.inLiveResize || (v.flags & Geom));
        if (boundsChanged && !localGeometry && state!=1 && state!=2)
            [w setFrame:rectFromBounds(b) display:YES];
        if (first && state != 1) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            [NSApp activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
            [w makeKeyAndOrderFront:nil];
            [w makeFirstResponder:v.canvas];
        } else if (first) {
            [w orderFront:nil];
        }
        if (stateChanged) {
            if (state==1 && !w.miniaturized) [w miniaturize:nil];
            if (state==2 && !w.zoomed) [w zoom:nil];
            // Remote focus is a badge/state, never a request to steal local focus.
        }
        if (boundsChanged && !localGeometry) v.flags &= ~Geom;
        v.previousFrame=boundsFromRect(w.frame);
        v.remoteBounds=b;
        v.remoteState=state;
    } @finally {remoteDepth--;}
}

void *rd_client_mac_create(const char *title,RDClientBounds b,uint32_t state,bool closable) {
    @autoreleasepool {
        RDClientSurface *v=[RDClientSurface new];
        NSUInteger style=NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable|NSWindowStyleMaskResizable;
        NSRect content=[NSWindow contentRectForFrameRect:rectFromBounds(b) styleMask:style];
        NSWindow *w=[[NSWindow alloc] initWithContentRect:content styleMask:style backing:NSBackingStoreBuffered defer:NO];
        if (!w) return NULL;
        w.acceptsMouseMovedEvents=YES;
        w.colorSpace=NSColorSpace.sRGBColorSpace; w.releasedWhenClosed=NO; w.tabbingMode=NSWindowTabbingModeDisallowed;
        v.window=w;v.canvas=[[RDClientCanvas alloc] initWithFrame:NSMakeRect(0,0,NSWidth(content),NSHeight(content))];
        w.contentView=v.canvas;w.delegate=v;
        update(v,title,b,state,closable,YES);
        v.flags=0;
        return (__bridge_retained void *)v;
    }
}
void rd_client_mac_update(void *raw,const char *title,RDClientBounds b,uint32_t state,bool closable){
    @autoreleasepool {update((__bridge RDClientSurface*)raw,title,b,state,closable,NO);}
}
bool rd_client_mac_present(void *raw,const uint8_t *bytes,size_t size,uint32_t width,uint32_t height,uint32_t stride) {
    @autoreleasepool {
        RDClientSurface *v=(__bridge RDClientSurface*)raw;
        CFDataRef copy=CFDataCreate(kCFAllocatorDefault,bytes,size);
        if (!copy) return false;
        CGDataProviderRef provider=CGDataProviderCreateWithCFData(copy);CFRelease(copy);
        if (!provider) return false;
        CGColorSpaceRef space=CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGImageRef image=CGImageCreate(width,height,8,32,stride,space,kCGBitmapByteOrder32Little|kCGImageAlphaNoneSkipFirst,
                  provider,NULL,true,kCGRenderingIntentDefault);
        CGColorSpaceRelease(space);CGDataProviderRelease(provider);
        if (!image) return false;
        [v.canvas replaceImage:image];[v.canvas displayIfNeeded];
        return true;
    }
}
RDClientEvents rd_client_mac_events(void *raw){
    RDClientSurface *v=(__bridge RDClientSurface*)raw;
    RDClientEvents ev={v.newest,v.flags};v.flags=0;return ev;
}
void rd_client_mac_drop(void *raw) {
    @autoreleasepool {
        RDClientSurface *v=(__bridge_transfer RDClientSurface*)raw;
        remoteDepth++;
        @try {v.window.delegate=nil;[v.window close];} @finally {remoteDepth--;}
    }
}
// Sample the rendered content view, using the same NSView drawing implementation as the window.
bool rd_client_mac_center_pixel(void *raw,uint8_t *rgb){
    @autoreleasepool {
        RDClientCanvas *canvas=((__bridge RDClientSurface*)raw).canvas;
        uint8_t data[4]={0};
        CGColorSpaceRef space=CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef context=CGBitmapContextCreate(data,1,1,8,4,space,kCGImageAlphaNoneSkipLast|kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(space);
        if (!context) return false;
        CGContextTranslateCTM(context,-floor(NSMidX(canvas.bounds)),-floor(NSMidY(canvas.bounds)));
        NSGraphicsContext *target=[NSGraphicsContext graphicsContextWithCGContext:context flipped:NO];
        [canvas displayRectIgnoringOpacity:canvas.bounds inContext:target];
        memcpy(rgb,data,3);CGContextRelease(context);
        return true;
    }
}

bool rd_client_mac_work_area(RDClientBounds *out) {
    NSScreen *screen=NSScreen.screens.firstObject;
    if (!screen) return false;
    *out=boundsFromRect(screen.visibleFrame);
    return true;
}

void rd_client_mac_request_close(void *raw){
    RDClientSurface *v=(__bridge RDClientSurface*)raw;
    [v.window performClose:nil];
}
bool rd_client_mac_viewport(void *raw,double *values){
    RDClientSurface *v=(__bridge RDClientSurface*)raw;
    NSRect r=v.canvas.imageRect;
    if (NSIsEmptyRect(r)) return false;
    values[0]=r.origin.x;values[1]=NSHeight(v.canvas.bounds)-NSMaxY(r);
    values[2]=NSWidth(r);values[3]=NSHeight(r);
    return true;
}

size_t rd_client_mac_surface_count(void){
    size_t count=0;
    for (NSWindow *w in NSApp.windows) {
        if ([w.contentView isKindOfClass:RDClientCanvas.class] && (w.visible || w.miniaturized)) count++;
    }
    return count;
}
void rd_client_mac_set_local_bounds(void *raw,RDClientBounds b){
    RDClientSurface *v=(__bridge RDClientSurface*)raw;
    [v.window setFrame:rectFromBounds(b) display:YES];
}

uint64_t rd_client_mac_number(void *raw) {
    RDClientSurface *surface = (__bridge RDClientSurface *)raw;
    return (uint64_t)surface.window.windowNumber;
}

bool rd_client_mac_arm_local_file_drop(void *raw) {
    RDClientCanvas *canvas = ((__bridge RDClientSurface *)raw).canvas;
    [canvas armLocalFileDrop];
    return canvas.localDropArmedUntil > 0;
}
void rd_client_mac_cancel_local_file_drop(void *raw) {
    [((__bridge RDClientSurface *)raw).canvas cancelLocalFileDrop];
}
const char *rd_client_mac_take_local_file_drop(void *raw) {
    @autoreleasepool {
        RDClientCanvas *canvas = ((__bridge RDClientSurface *)raw).canvas;
        if (!canvas.localDroppedPaths.count) {
            if (canvas.localDropArmedUntil &&
                canvas.localDropArmedUntil <= NSProcessInfo.processInfo.systemUptime)
                [canvas cancelLocalFileDrop];
            return NULL;
        }
        NSArray<NSString *> *paths = canvas.localDroppedPaths;
        NSTimeInterval expires = canvas.localDropExpires;
        [canvas cancelLocalFileDrop];
        if (expires <= NSProcessInfo.processInfo.systemUptime) return NULL;
        NSData *data = [NSJSONSerialization dataWithJSONObject:paths options:0 error:NULL];
        if (!data || data.length > 65536) return NULL;
        char *out = malloc(data.length + 1);
        if (!out) return NULL;
        memcpy(out, data.bytes, data.length);
        out[data.length] = '\0';
        return out;
    }
}

// Drain every local event in the exact order it was produced. Caller frees.
const char *rd_client_mac_take_events(void *raw) {
    @autoreleasepool {
        RDClientCanvas *canvas=((__bridge RDClientSurface *)raw).canvas;
        NSArray *items=canvas.events;
        BOOL overflow=canvas.overflow;
        if (!items.count && !overflow) return NULL;
        canvas.events=[NSMutableArray array];
        canvas.overflow=NO;
        NSMutableArray *out=[items mutableCopy] ?: [NSMutableArray array];
        if (overflow) [out addObject:@{@"kind":@"overflow"}];
        NSData *data=[NSJSONSerialization dataWithJSONObject:out options:0 error:NULL];
        if (!data) return NULL;
        char *s=(char *)malloc(data.length+1);
        if (!s) return NULL;
        memcpy(s,data.bytes,data.length); s[data.length]='\0';
        return s;
    }
}
// Legacy single-click reader for the lifecycle probe: consumes the first click
// without disturbing keystrokes queued after it.
bool rd_client_mac_take_click(void *raw,double *values) {
    RDClientCanvas *canvas=((__bridge RDClientSurface *)raw).canvas;
    NSUInteger index=[canvas.events indexOfObjectPassingTest:^BOOL(NSDictionary *e,NSUInteger k __unused,BOOL *stop __unused){
        return [e[@"kind"] isEqual:@"click"];
    }];
    if (index==NSNotFound) return false;
    NSDictionary *e=canvas.events[index];
    values[0]=[e[@"x"] doubleValue]; values[1]=[e[@"y"] doubleValue];
    values[2]=[e[@"vx"] doubleValue]; values[3]=[e[@"vy"] doubleValue];
    values[4]=[e[@"vw"] doubleValue]; values[5]=[e[@"vh"] doubleValue];
    values[6]=[e[@"dx"] doubleValue]; values[7]=[e[@"dy"] doubleValue];
    [canvas.events removeObjectAtIndex:index];
    return true;
}
void rd_client_mac_free_string(char *s) { free(s); }

