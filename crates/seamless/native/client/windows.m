#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdint.h>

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
@interface RDClientCanvas : NSView { CGImageRef _frameImage; }
- (void)replaceImage:(CGImageRef)next;
- (NSRect)imageRect;
@property NSMutableArray<NSArray<NSNumber *> *> *clicks;
@end
@implementation RDClientCanvas
- (BOOL)isOpaque { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)enqueue:(NSEvent *)event dx:(double)dx dy:(double)dy {
    NSRect image = self.imageRect;
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (NSIsEmptyRect(image) || !NSPointInRect(p,image)) return;
    if (!_clicks) _clicks = [NSMutableArray array];
    if (_clicks.count >= 16) return;
    CGFloat height = NSHeight(self.bounds);
    [_clicks addObject:@[@(p.x), @(height-p.y), @(NSMinX(image)), @(height-NSMaxY(image)), @(NSWidth(image)), @(NSHeight(image)), @(dx), @(dy)]];
}
- (void)mouseDown:(NSEvent *)event { [self enqueue:event dx:0 dy:0]; }
- (void)scrollWheel:(NSEvent *)event {
    double units = event.hasPreciseScrollingDeltas ? 24.0 : 1.0;
    double dx = -event.scrollingDeltaX / units, dy = -event.scrollingDeltaY / units;
    if (dx != 0 || dy != 0) [self enqueue:event dx:dx dy:dy];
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
    [[NSColor blackColor] setFill]; NSRectFill(dirty);
    if (_frameImage) {
        CGContextRef ctx=NSGraphicsContext.currentContext.CGContext;
        CGContextSetInterpolationQuality(ctx,kCGInterpolationHigh);
        CGContextDrawImage(ctx,NSRectToCGRect(self.imageRect),_frameImage);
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
- (void)windowDidBecomeKey:(NSNotification *)note { if (!remoteDepth) _flags|=Focus; }
- (void)windowWillMiniaturize:(NSNotification *)note { if (!remoteDepth) _flags|=Mini; }
- (BOOL)windowShouldClose:(NSWindow *)sender {
    if (!remoteDepth && _closable) _flags|=Close;
    return NO;
}
@end

bool rd_client_mac_ready(void) {
    if (!NSThread.isMainThread) return false;
    [NSApplication sharedApplication];
    return NSApp!=nil;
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
        if (boundsChanged && state!=1 && state!=2) [w setFrame:rectFromBounds(b) display:YES];
        if (first) [w orderFront:nil];
        if (stateChanged) {
            if (state==1 && !w.miniaturized) [w miniaturize:nil];
            if (state==2 && !w.zoomed) [w zoom:nil];
            if (state==3) [w makeKeyAndOrderFront:nil];
        }
        if (boundsChanged) v.flags &= ~Geom;
        v.previousFrame=boundsFromRect(w.frame);
        v.remoteBounds=b;
        v.remoteState=state;
    } @finally {remoteDepth--;}
}

void *rd_client_mac_create(const char *title,RDClientBounds b,uint32_t state,bool closable) {
    @autoreleasepool {
        RDClientSurface *v=[RDClientSurface new];
        NSUInteger style=NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable|NSWindowStyleMaskResizable|NSWindowStyleMaskFullSizeContentView;
        NSRect content=[NSWindow contentRectForFrameRect:rectFromBounds(b) styleMask:style];
        NSWindow *w=[[NSWindow alloc] initWithContentRect:content styleMask:style backing:NSBackingStoreBuffered defer:NO];
        if (!w) return NULL;
        // The captured frame already includes the remote title bar. Keep the
        // native chrome interactive while drawing that complete frame beneath it.
        w.titleVisibility=NSWindowTitleHidden;
        w.titlebarAppearsTransparent=YES;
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

bool rd_client_mac_take_click(void *raw,double *values) {
    RDClientCanvas *canvas=((__bridge RDClientSurface *)raw).canvas;
    NSArray<NSNumber *> *click=canvas.clicks.firstObject;
    if (!click) return false;
    for (NSUInteger i=0;i<8;i++) values[i]=click[i].doubleValue;
    [canvas.clicks removeObjectAtIndex:0];
    return true;
}
