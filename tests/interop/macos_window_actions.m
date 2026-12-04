#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import "backend.h"

static void store(NSURL *out, NSDictionary *object) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingPrettyPrinted error:NULL];
    [data writeToURL:out atomically:YES];
}
static NSDictionary *readJSON(NSURL *file) {
    NSData *data = [NSData dataWithContentsOfURL:file];
    return data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
}
@interface Controls : NSObject
@property NSWindow *window;
@property NSTextField *field;
@property NSButton *button;
@property NSUInteger presses;
@end
@implementation Controls
- (void)press:(id)sender { self.presses += 1; }
- (instancetype)initWithTitle:(NSString *)title {
    if (!(self = [super init])) return nil;
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(140,260,330,165)
        styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    self.window.title = title;
    self.button = [NSButton buttonWithTitle:@"Fixture button" target:self action:@selector(press:)];
    self.field = [NSTextField textFieldWithString:@"untouched"];
    self.button.frame = NSMakeRect(30,95,165,32);
    self.field.frame = NSMakeRect(30,40,210,28);
    for (NSView *v in @[self.button,self.field]) [self.window.contentView addSubview:v];
    [self.window orderFront:nil];
    return self;
}
- (NSArray *)center:(NSView *)v {
    NSPoint p = [self.window convertPointToScreen:[v convertPoint:NSMakePoint(NSMidX(v.bounds),NSMidY(v.bounds)) toView:nil]];
    return @[@(lrint(p.x)), @(lrint(NSMaxY(NSScreen.screens.firstObject.frame)-p.y))];
}
- (NSDictionary *)snapshot {
    NSRect r=self.window.frame;
    return @{@"window":@(self.window.windowNumber),@"bounds":@{@"x":@(r.origin.x),@"y":@(NSMaxY(NSScreen.screens.firstObject.frame)-NSMaxY(r)),@"w":@(r.size.width),@"h":@(r.size.height)},@"button":[self center:self.button],@"field":[self center:self.field],@"presses":@(self.presses),@"text":self.field.stringValue};
}
@end

static int act(NSDictionary *window, pid_t pid, NSString *control, NSDictionary *action, void *previous,void **selection) {
    NSArray *point=window[control];
    NSData *json=[NSJSONSerialization dataWithJSONObject:@{@"bounds":window[@"bounds"],@"action":action} options:0 error:NULL];
    NSString *s=[[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    RdMacResult r=rd_mac_background([window[@"window"] unsignedIntValue],pid,[point[0] intValue],[point[1] intValue],s.UTF8String,previous,selection);
    rd_mac_free(r.bytes);
    return r.status;
}
static void pump(double seconds) {
    NSDate *end=[NSDate dateWithTimeIntervalSinceNow:seconds];
    do {
        NSEvent *e=[NSApp nextEventMatchingMask:NSEventMaskAny untilDate:[NSDate dateWithTimeIntervalSinceNow:.01] inMode:NSDefaultRunLoopMode dequeue:YES];
        if (e) [NSApp sendEvent:e];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.005]];
        [NSApp updateWindows];
    } while (end.timeIntervalSinceNow>0);
}
int main(int argc, const char **argv) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        if (argc == 3 && !strcmp(argv[1],"--target")) {
            NSURL *out=[NSURL fileURLWithPath:@(argv[2])];
            Controls *a=[[Controls alloc] initWithTitle:@"Kiteclef · Target"];
            Controls *b=[[Controls alloc] initWithTitle:@"Kiteclef · Decoy"];
            pid_t parent=getppid();
            for (int i=0;i<900 && getppid()==parent;i++) {
                store(out,@{@"target":[a snapshot],@"decoy":[b snapshot]});
                pump(.05);
            }
            return 0;
        }
        NSURL *out=[NSURL fileURLWithPath:[@"~/Library/Logs/Kiteclef Window Interaction Check.json" stringByExpandingTildeInPath]];
        NSURL *tmp=[NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString] isDirectory:YES];
        [NSFileManager.defaultManager createDirectoryAtURL:tmp withIntermediateDirectories:NO attributes:nil error:NULL];
        NSURL *snap=[tmp URLByAppendingPathComponent:@"windows.json"];
        NSTask *child=[NSTask new];
        child.executableURL=NSBundle.mainBundle.executableURL;
        child.arguments=@[@"--target",snap.path];
        if (![child launchAndReturnError:NULL]) return 1;
        Controls *sentinel=[[Controls alloc] initWithTitle:@"Kiteclef · Local sentinel"];
        [sentinel.window setFrameOrigin:NSMakePoint(160,275)];
        [sentinel.window orderFront:nil];
        NSDictionary *state=nil;
        for (int i=0;i<100 && !state;i++) {pump(.05);state=readJSON(snap);}
        if (!state){[child terminate];return 2;}
        // Wait for WindowServer's initial appearance animation, which otherwise
        // reports a transient CG frame different from the requested NSWindow frame.
        BOOL stable=NO;
        for (int i=0;i<90 && !stable;i++) {
            pump(.04);
            NSDictionary *t=readJSON(snap)[@"target"], *b=t[@"bounds"];
            NSArray *rows=CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow,[t[@"window"] unsignedIntValue]));
            NSDictionary *row=rows.firstObject;
            CGRect rect=CGRectZero;
            stable=[row[(id)kCGWindowIsOnscreen] boolValue] && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)row[(id)kCGWindowBounds],&rect)
                && CGRectEqualToRect(rect,CGRectMake([b[@"x"] doubleValue],[b[@"y"] doubleValue],[b[@"w"] doubleValue],[b[@"h"] doubleValue]));
        }
        // Baseline for control routing inside this process, independent of AX trust.
        NSPoint baseline=NSEvent.mouseLocation;
        pid_t front=NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
        [sentinel.button performClick:nil];
        sentinel.field.stringValue=@"in-process fixture";
        BOOL direct=(sentinel.presses==1 && [sentinel.field.stringValue isEqual:@"in-process fixture"]);
        NSDictionary *window=state[@"target"];
        void *field=NULL,*unused=NULL;
        int press=act(window,child.processIdentifier,@"button",@{@"kind":@"press"},NULL,&unused);
        int chosen=act(window,child.processIdentifier,@"field",@{@"kind":@"press"},NULL,&field);
        int text=act(window,child.processIdentifier,@"field",@{@"kind":@"set_text",@"text":@"confirmed background value"},field,&unused);
        rd_mac_release_field(field);
        pump(.45);
        state=readJSON(snap);
        BOOL targeted=[state[@"target"][@"presses"] integerValue]==1 && [state[@"target"][@"text"] isEqual:@"confirmed background value"];
        BOOL untouched=[state[@"decoy"][@"presses"] integerValue]==0 && [state[@"decoy"][@"text"] isEqual:@"untouched"];
        BOOL cursor=NSEqualPoints(baseline,NSEvent.mouseLocation), focus=(front==NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier);
        BOOL trusted=AXIsProcessTrusted(),record=CGPreflightScreenCaptureAccess();
        BOOL ok=trusted&&record ? (targeted&&press==0&&text==0) : (press==2&&text==2&&!targeted);
        NSDictionary *report=@{@"accessibility":@(trusted),@"screen_recording":@(record),@"direct_controls":@(direct),@"select_status":@(chosen),@"press_status":@(press),@"text_status":@(text),@"target_received":@(targeted),@"decoy_unchanged":@(untouched),@"cursor_unchanged":@(cursor),@"frontmost_unchanged":@(focus),@"passed":@(direct&&ok&&untouched&&cursor&&focus)};
        store(out,report);
        [child terminate]; [child waitUntilExit];
        [NSFileManager.defaultManager removeItemAtURL:tmp error:NULL];
        return [report[@"passed"] boolValue]?0:3;
    }
}
