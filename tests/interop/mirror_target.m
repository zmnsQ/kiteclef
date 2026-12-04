#define main kiteclef_helper_main
#include "../../crates/media/macos/MirrorDisplay.m"
#undef main
int main(void) {
  @autoreleasepool {
    __attribute__((objc_precise_lifetime)) id target =
        makeDisplay(1600, 1000, 60, @"Kiteclef temporary test target");
    CGDirectDisplayID did = [target displayID];
    if (!did || !waitFor(^BOOL {
          return CGDisplayIsActive(did);
        }))
      return 2;
    emit(@{@"id" : stableID(did)});
    while (getchar() == 'q') {
      [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.05]];
      CGDirectDisplayID master = CGDisplayMirrorsDisplay(did);
      CGDisplayModeRef m = CGDisplayCopyDisplayMode(master ? master : did);
      CGRect bounds = CGDisplayBounds(did);
      emit(@{
        @"mirror" : @(master != 0),
        @"master" : stableID(master ? master : did),
        @"width" : @(m ? CGDisplayModeGetPixelWidth(m) : 0),
        @"height" : @(m ? CGDisplayModeGetPixelHeight(m) : 0),
        @"origin_x" : @(bounds.origin.x),
        @"origin_y" : @(bounds.origin.y)
      });
      if (m)
        CGDisplayModeRelease(m);
    }
  }
  return 0;
}
