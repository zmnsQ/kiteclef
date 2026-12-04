// Each session owns a separate WindowServer connection and a short-lived display.
// Quartz has a public mirror API. The optional display constructor is resolved
// at runtime so an unsupported macOS version can still capture physical screens.
#import <ColorSync/ColorSync.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <signal.h>
#include <unistd.h>

@interface NSObject (KiteclefVirtualDisplay)
- (void)setQueue:(dispatch_queue_t)queue;
- (void)setName:(NSString *)name;
- (void)setMaxPixelsWide:(uint32_t)width;
- (void)setMaxPixelsHigh:(uint32_t)height;
- (void)setSizeInMillimeters:(CGSize)size;
- (void)setVendorID:(uint32_t)value;
- (void)setProductID:(uint32_t)value;
- (void)setSerialNum:(uint32_t)value;
- (id)initWithDescriptor:(id)descriptor;
- (id)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(double)rate;
- (void)setHiDPI:(unsigned)value;
- (void)setModes:(NSArray *)modes;
- (BOOL)applySettings:(id)settings;
- (CGDirectDisplayID)displayID;
@end

static BOOL available(void) {
  NSDictionary *requirements = @{
    @"CGVirtualDisplayDescriptor" : @[
      @"setQueue:", @"setName:", @"setMaxPixelsWide:", @"setMaxPixelsHigh:",
      @"setSizeInMillimeters:", @"setVendorID:", @"setProductID:", @"setSerialNum:"
    ],
    @"CGVirtualDisplaySettings" : @[ @"setHiDPI:", @"setModes:" ],
    @"CGVirtualDisplayMode" : @[ @"initWithWidth:height:refreshRate:" ],
    @"CGVirtualDisplay" : @[ @"initWithDescriptor:", @"applySettings:", @"displayID" ]
  };
  for (NSString *name in requirements) {
    Class type = NSClassFromString(name);
    for (NSString *method in requirements[name]) {
      if (![type instancesRespondToSelector:NSSelectorFromString(method)])
        return NO;
    }
  }
  return YES;
}

static BOOL validMode(NSInteger w, NSInteger h, NSInteger fps) {
  return w >= 180 && w <= 4096 && h >= 180 && h <= 4096 && !(w % 2 || h % 2) &&
         w * h <= 3840 * 2160 && fps >= 24 && fps <= 240 && w * h * fps <= 3840L * 2160 * 144;
}

static NSDictionary *modeInfo(NSInteger w, NSInteger h, NSInteger hz) {
  return @{@"width" : @(w), @"height" : @(h), @"fps" : @(hz)};
}

static id makeDisplay(NSInteger w, NSInteger h, NSInteger hz, NSString *name) {
  if (!validMode(w, h, hz) || !available())
    return nil;
  id desc = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
  [desc setQueue:dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0)];
  [desc setName:name];
  [desc setVendorID:0x4b43];
  [desc setProductID:0x4b];
  [desc setSerialNum:1 + arc4random_uniform(UINT32_MAX - 1)];
  [desc setMaxPixelsWide:(uint32_t)w];
  [desc setMaxPixelsHigh:(uint32_t)h];
  [desc setSizeInMillimeters:CGSizeMake(w * 25.4 / 200, h * 25.4 / 200)];
  id display = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:desc];
  id settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
  [settings setHiDPI:1];
  id mode = [[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:w / 2
                                                                       height:h / 2
                                                                  refreshRate:hz];
  if (!mode)
    return nil;
  [settings setModes:@[mode]];
  return [display applySettings:settings] ? display : nil;
}

static NSString *stableID(CGDirectDisplayID display) {
  CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(display);
  if (!uuid)
    return nil;
  NSString *s = CFBridgingRelease(CFUUIDCreateString(NULL, uuid));
  CFRelease(uuid);
  return s;
}

static CGDirectDisplayID physicalScreen(NSString *uuid) {
  if (!uuid.length || [uuid isEqual:@"primary"])
    return CGMainDisplayID();
  CGDirectDisplayID ids[64];
  uint32_t count = 0;
  if (CGGetOnlineDisplayList(64, ids, &count) != kCGErrorSuccess)
    return 0;
  for (uint32_t i = 0; i < count; ++i)
    if ([uuid isEqual:stableID(ids[i])])
      return ids[i];
  return 0;
}

static BOOL mirror(CGDirectDisplayID follower, CGDirectDisplayID master) {
  CGDisplayConfigRef cfg = NULL;
  if (!follower || CGBeginDisplayConfiguration(&cfg) != kCGErrorSuccess)
    return NO;
  if (CGConfigureDisplayMirrorOfDisplay(cfg, follower, master) != kCGErrorSuccess) {
    CGCancelDisplayConfiguration(cfg);
    return NO;
  }
  return CGCompleteDisplayConfiguration(cfg, kCGConfigureForAppOnly) == kCGErrorSuccess;
}

static void emit(NSDictionary *json) {
  NSData *data = [NSJSONSerialization dataWithJSONObject:json options:0 error:NULL];
  fwrite(data.bytes, 1, data.length, stdout);
  fputc('\n', stdout);
  fflush(stdout);
}

static BOOL waitFor(BOOL (^condition)(void)) {
  NSTimeInterval end = NSProcessInfo.processInfo.systemUptime + 3;
  while (NSProcessInfo.processInfo.systemUptime < end) {
    if (condition())
      return YES;
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.015]];
    usleep(10000);
  }
  return condition();
}

static BOOL selectRetinaMode(CGDirectDisplayID display, NSInteger w, NSInteger h, NSInteger hz) {
  NSDictionary *options = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
  NSArray *modes = CFBridgingRelease(CGDisplayCopyAllDisplayModes(display, (__bridge CFDictionaryRef)options));
  for (id item in modes) {
    CGDisplayModeRef m = (__bridge CGDisplayModeRef)item;
    if (CGDisplayModeGetWidth(m) * 2 == (size_t)w && CGDisplayModeGetHeight(m) * 2 == (size_t)h &&
        CGDisplayModeGetPixelWidth(m) == (size_t)w && CGDisplayModeGetPixelHeight(m) == (size_t)h &&
        fabs(CGDisplayModeGetRefreshRate(m) - hz) < 1) {
      return CGDisplaySetDisplayMode(display, m, NULL) == kCGErrorSuccess;
    }
  }
  return NO;
}

static BOOL command(NSString *key) {
  char line[256];
  if (!fgets(line, sizeof(line), stdin))
    return NO;
  NSData *data = [NSData dataWithBytes:line length:strlen(line)];
  id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
  return [value isKindOfClass:[NSDictionary class]] && [value[key] isEqual:@YES];
}

static int lease(CGDirectDisplayID physical, NSInteger w, NSInteger h, NSInteger hz) {
  if (!validMode(w, h, hz) || !available() || !physical || !CGDisplayIsActive(physical) ||
      CGDisplayIsInMirrorSet(physical)) {
    emit(@{@"error" : @"Display unavailable, already mirrored, or unsupported mode"});
    return 1;
  }
  emit(@{@"ready" : @YES});
  if (!command(@"apply"))
    return 1;
  __block CGDirectDisplayID master = 0;
  @autoreleasepool {
    // At 720p an exact 2x backing would leave a 640x360-point desktop.
    // Some Macs keep it offline. Use the requested logical desktop with
    // Retina backing in this range; the negotiated stream retains its size.
    BOOL useLogicalSize = (w < 1600 || h < 1000) && validMode(w * 2, h * 2, hz);
    NSInteger rasterW = useLogicalSize ? w * 2 : w;
    NSInteger rasterH = useLogicalSize ? h * 2 : h;
    __attribute__((objc_precise_lifetime)) id display =
        makeDisplay(rasterW, rasterH, hz, @"Kiteclef HiDPI");
    master = [display displayID];
    if (!master || !waitFor(^BOOL {
          return CGDisplayIsActive(master);
        })) {
      emit(@{@"error" : @"WindowServer could not activate the virtual HiDPI screen"});
      return 1;
    }
    if (!selectRetinaMode(master, rasterW, rasterH, hz)) {
      emit(@{@"error" : @"WindowServer could not select the requested Retina mode"});
      return 1;
    }
    BOOL configured = NO;
    @try {
      configured = mirror(physical, master);
      BOOL exact = configured && waitFor(^BOOL {
                     CGDisplayModeRef mode = CGDisplayCopyDisplayMode(master);
                     BOOL ok = mode && CGDisplayMirrorsDisplay(physical) == master &&
                               CGDisplayModeGetPixelWidth(mode) == (size_t)rasterW &&
                               CGDisplayModeGetPixelHeight(mode) == (size_t)rasterH &&
                               CGDisplayModeGetWidth(mode) * 2 == (size_t)rasterW &&
                               CGDisplayModeGetHeight(mode) * 2 == (size_t)rasterH &&
                               fabs(CGDisplayModeGetRefreshRate(mode) - hz) < 1;
                     if (mode)
                       CGDisplayModeRelease(mode);
                     return ok;
                   });
      NSString *uuid = stableID(master);
      if (!exact || !uuid) {
        emit(@{
          @"error" : @"macOS did not accept the requested mirror source, pixels or refresh rate"
        });
        return 1;
      }
      emit(@{@"proposed" : @{@"display_id" : uuid, @"mode" : modeInfo(rasterW, rasterH, hz),
                            @"stream_mode" : modeInfo(w, h, hz), @"scale" : @2, @"mirror" : @YES}});
      if (!command(@"hold"))
        return 1;
      emit(@{@"leased" : @YES});
      command(@"release"); // An unexpected EOF also ends the lease.
    } @finally {
      if (configured && CGDisplayMirrorsDisplay(physical) == master)
        mirror(physical, kCGNullDirectDisplay);
      display = nil;
    }
  }
  BOOL restored = waitFor(^BOOL {
    return CGDisplayMirrorsDisplay(physical) != master;
  });
  emit(restored
           ? @{@"released" : @YES}
           : @{@"error" : @"WindowServer has not confirmed display restoration"});
  return restored ? 0 : 1;
}

int main(int argc, const char **argv) {
  @autoreleasepool {
    @try {
      NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
      // Once the guardian connection has closed, WindowServer withdraws its
      // display. Verify from a separate process with a fresh display inventory.
      if (argc == 3 && !strcmp(argv[1], "--verify-released")) {
        BOOL gone = waitFor(^BOOL {
          return physicalScreen(args[2]) == 0;
        });
        emit(@{@"released" : @(gone)});
        return gone ? 0 : 1;
      }
      if (argc >= 2 && !strcmp(argv[1], "--list")) {
        BOOL supported = available();
        NSMutableArray *modes = [NSMutableArray new];
        NSArray *sizes = @[
          @[ @1280, @720 ], @[ @1280, @800 ], @[ @1600, @900 ], @[ @1920, @1080 ],
          @[ @1920, @1200 ], @[ @2560, @1440 ], @[ @2560, @1600 ], @[ @3440, @1440 ],
          @[ @3840, @2160 ]
        ];
        if (supported) {
          for (NSArray *size in sizes)
            for (NSNumber *hz in @[ @30, @60, @90, @120, @144, @240 ]) {
              NSInteger w = [size[0] integerValue], h = [size[1] integerValue];
              if (validMode(w, h, hz.integerValue))
                [modes addObject:modeInfo(w, h, hz.integerValue)];
            }
          if (argc == 5) {
            NSInteger w = args[2].integerValue, h = args[3].integerValue, hz = args[4].integerValue;
            if (validMode(w, h, hz) && ![modes containsObject:modeInfo(w, h, hz)])
              [modes addObject:modeInfo(w, h, hz)];
          }
        }
        emit(@{
          @"provider" : @"macos",
          @"configurable" : @(supported),
          @"driver_installed" : @(supported),
          @"installed" : @(supported),
          @"supported_modes" : modes,
          @"temporary_only" : @YES,
          @"mirror" : @YES
        });
        return 0;
      }
      if (argc == 6 && !strcmp(argv[1], "--lease")) {
        return lease(physicalScreen(args[5]), args[2].integerValue, args[3].integerValue,
                     args[4].integerValue);
      }
      return 2;
    } @catch (NSException *e) {
      emit(@{
        @"error" : [NSString stringWithFormat:@"macOS virtual display unavailable (%@)", e.name]
      });
      return 1;
    }
  }
}
