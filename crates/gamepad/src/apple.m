#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <GameController/GameController.h>
#import <CoreHaptics/CoreHaptics.h>
#include <stdint.h>
#include <math.h>

typedef struct {
    uint16_t buttons;
    int16_t sticks[4];
    uint8_t triggers[2];
    uint8_t dpad;
} RDPadState;

@interface RDPhysicalPad : NSObject
@property(strong) GCController *controller;
@property BOOL monitoring;
@property(strong) NSMutableDictionary<NSString *, CHHapticEngine *> *engines;
@property(strong) NSMutableDictionary<NSString *, id<CHHapticPatternPlayer>> *players;
@end
@implementation RDPhysicalPad
@end

size_t rd_pads_list(void **out, size_t capacity) {
    @autoreleasepool {
        size_t count = 0;
        for (GCController *controller in GCController.controllers) {
            if (count == capacity) break;
            if ([controller.vendorName hasPrefix:@"Kiteclef Virtual Gamepad"]) continue;
            if (@available(macOS 10.15, *)) {
                if ([controller.productCategory hasPrefix:@"Kiteclef Virtual Gamepad"]) continue;
            }
            RDPhysicalPad *pad = [RDPhysicalPad new];
            pad.controller = controller;
            pad.engines = [NSMutableDictionary new];
            pad.players = [NSMutableDictionary new];
            out[count++] = (__bridge_retained void *)pad;
        }
        return count;
    }
}

bool rd_pad_describe(void *raw, char *identifier, size_t id_capacity,
                     char *name, size_t name_capacity, char *category, size_t category_capacity) {
    @autoreleasepool {
        static char identity_key;
        GCController *controller = ((__bridge RDPhysicalPad *)raw).controller;
        @synchronized(controller) {
            NSString *identity = objc_getAssociatedObject(controller, &identity_key);
            if (!identity) {
                identity = NSUUID.UUID.UUIDString;
                objc_setAssociatedObject(controller, &identity_key, identity, OBJC_ASSOCIATION_COPY_NONATOMIC);
            }
            strlcpy(identifier, identity.UTF8String, id_capacity);
            NSString *product = nil;
            if (@available(macOS 10.15, *)) product = controller.productCategory;
            NSString *display = controller.vendorName.length ? controller.vendorName : product;
            strlcpy(name, (display ?: @"Game controller").UTF8String, name_capacity);
            strlcpy(category, (product ?: @"").UTF8String, category_capacity);
            return controller.extendedGamepad != nil;
        }
    }
}

static NSInteger monitors;
static BOOL previousMonitoring;
void rd_pad_start_sampling(void *raw) {
    RDPhysicalPad *pad = (__bridge RDPhysicalPad *)raw;
    if (@available(macOS 11.3, *)) {
        @synchronized([GCController class]) {
            if (!pad.monitoring) {
                if (monitors++ == 0) {
                    previousMonitoring = GCController.shouldMonitorBackgroundEvents;
                    GCController.shouldMonitorBackgroundEvents = YES;
                }
                pad.monitoring = YES;
            }
        }
    }
}

void rd_pad_poll_events(void) {
    @autoreleasepool {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate date]];
    }
}

static int16_t axis(float value) {
    return (int16_t)lrintf(value * (value < 0 ? 32768.f : 32767.f));
}

bool rd_pad_poll(void *raw, RDPadState *out) {
    @autoreleasepool {
        RDPhysicalPad *pad = (__bridge RDPhysicalPad *)raw;
        if (![GCController.controllers containsObject:pad.controller]) return false;
        GCExtendedGamepad *g = pad.controller.extendedGamepad;
        uint16_t home = 0;
        if (@available(macOS 11.0, *)) home = g.buttonHome.pressed ? 0x400 : 0;
        out->buttons = (g.buttonA.pressed ? 0x1000 : 0) | (g.buttonB.pressed ? 0x2000 : 0)
          | (g.buttonX.pressed ? 0x4000 : 0) | (g.buttonY.pressed ? 0x8000 : 0)
          | (g.leftShoulder.pressed ? 0x100 : 0) | (g.rightShoulder.pressed ? 0x200 : 0)
          | (g.leftThumbstickButton.pressed ? 0x40 : 0) | (g.rightThumbstickButton.pressed ? 0x80 : 0)
          | (g.buttonMenu.pressed ? 0x10 : 0) | (g.buttonOptions.pressed ? 0x20 : 0) | home;
        out->sticks[0] = axis(g.leftThumbstick.xAxis.value);
        out->sticks[1] = axis(g.leftThumbstick.yAxis.value);
        out->sticks[2] = axis(g.rightThumbstick.xAxis.value);
        out->sticks[3] = axis(g.rightThumbstick.yAxis.value);
        out->triggers[0] = (uint8_t)lrintf(255.f * g.leftTrigger.value);
        out->triggers[1] = (uint8_t)lrintf(255.f * g.rightTrigger.value);
        out->dpad = g.dpad.up.pressed | (g.dpad.down.pressed << 1)
                  | (g.dpad.left.pressed << 2) | (g.dpad.right.pressed << 3);
        return true;
    }
}

static void stop_players(RDPhysicalPad *pad) {
    for (id<CHHapticPatternPlayer> p in pad.players.allValues) [p stopAtTime:0 error:nil];
    [pad.players removeAllObjects];
}

API_AVAILABLE(macos(11.0))
static bool play(RDPhysicalPad *pad, NSString *where, uint16_t intensity, uint16_t ms) {
    if (!intensity || !ms) return true;
    CHHapticEngine *engine = pad.engines[where];
    if (!engine) {
        engine = [pad.controller.haptics createEngineWithLocality:where];
        if (!engine) return false;
        pad.engines[where] = engine;
    }
    NSError *error = nil;
    if (![engine startAndReturnError:&error]) return false;
    CHHapticEventParameter *amp = [[CHHapticEventParameter alloc]
        initWithParameterID:CHHapticEventParameterIDHapticIntensity value:intensity/65535.f];
    CHHapticEvent *event = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
        parameters:@[amp] relativeTime:0 duration:ms/1000.0];
    CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[event] parameters:@[] error:&error];
    if (!pattern) return false;
    id<CHHapticPatternPlayer> player = [engine createPlayerWithPattern:pattern error:&error];
    if (!player || ![player startAtTime:0 error:&error]) return false;
    pad.players[where] = player;
    return true;
}

bool rd_pad_rumble(void *raw, uint16_t left, uint16_t right, uint16_t ms) {
    @autoreleasepool {
        RDPhysicalPad *pad = (__bridge RDPhysicalPad *)raw;
        stop_players(pad);
        if ((!left && !right) || !ms) return true;
        if (@available(macOS 11.0, *)) {
            NSSet *supported = pad.controller.haptics.supportedLocalities;
            if ([supported containsObject:GCHapticsLocalityLeftHandle] && [supported containsObject:GCHapticsLocalityRightHandle]) {
                bool ok = play(pad, GCHapticsLocalityLeftHandle, left, ms)
                       && play(pad, GCHapticsLocalityRightHandle, right, ms);
                if (!ok) stop_players(pad);
                return ok;
            }
            return play(pad, GCHapticsLocalityDefault, MAX(left, right), ms);
        }
        return false;
    }
}

void rd_pad_release(void *raw) {
    @autoreleasepool {
        RDPhysicalPad *pad = (__bridge_transfer RDPhysicalPad *)raw;
        if (@available(macOS 11.3, *)) {
            @synchronized([GCController class]) {
                if (pad.monitoring && --monitors == 0)
                    GCController.shouldMonitorBackgroundEvents = previousMonitoring;
            }
        }
        stop_players(pad);
        for (CHHapticEngine *engine in pad.engines.allValues) [engine stopWithCompletionHandler:nil];
    }
}

// Some generic USB/Bluetooth joysticks publish a HID product name but no
// GameController mapping. Inspect registry properties only, without opening
// the input device or requesting input monitoring.
#import <IOKit/IOKitLib.h>
#import <IOKit/hid/IOHIDLib.h>
#import <IOKit/hid/IOHIDKeys.h>
#import <IOKit/hid/IOHIDUsageTables.h>
typedef struct { uint64_t registryID; uint16_t vendor; char name[256]; } RDUnmappedPad;

size_t rd_unmapped_pads(RDUnmappedPad *out, size_t capacity) {
    @autoreleasepool {
        size_t n = 0;
        NSArray *usages = @[@(kHIDUsage_GD_GamePad), @(kHIDUsage_GD_Joystick)];
        for (NSNumber *usage in usages) {
            NSMutableDictionary *query = CFBridgingRelease(IOServiceMatching("IOHIDDevice"));
            if (!query) continue;
            query[@kIOPropertyMatchKey] = @{@kIOHIDPrimaryUsagePageKey:@(kHIDPage_GenericDesktop),
                                              @kIOHIDPrimaryUsageKey:usage};
            io_iterator_t it = 0;
            if (IOServiceGetMatchingServices(kIOMainPortDefault, (__bridge_retained CFDictionaryRef)query,&it) != KERN_SUCCESS) continue;
            io_service_t service;
            while (n < capacity && (service=IOIteratorNext(it))) {
                uint64_t registryID = 0;
                IORegistryEntryGetRegistryEntryID(service,&registryID);
                IOHIDDeviceRef device = IOHIDDeviceCreate(NULL,service);
                IOObjectRelease(service);
                if (!device) continue;
                NSString *name = (__bridge NSString *)IOHIDDeviceGetProperty(device,CFSTR(kIOHIDProductKey));
                NSNumber *vendor = (__bridge NSNumber *)IOHIDDeviceGetProperty(device,CFSTR(kIOHIDVendorIDKey));
                BOOL skip = !registryID || [name hasPrefix:@"Kiteclef Virtual Gamepad"] ||
                    [(__bridge NSNumber *)IOHIDDeviceGetProperty(device,CFSTR("GCSyntheticDevice")) boolValue];
                if (!skip) {
                    if (@available(macOS 11.0,*)) {
                        static NSCache<NSNumber *,NSNumber *> *supported;
                        static dispatch_once_t once;
                        dispatch_once(&once, ^{ supported=[NSCache new]; supported.countLimit=128; });
                        NSNumber *key=@(registryID), *known=[supported objectForKey:key];
                        if (!known) {
                            known=@([GCController supportsHIDDevice:device]);
                            [supported setObject:known forKey:key];
                        }
                        skip=known.boolValue;
                    }
                }
                if (!skip) {
                    out[n].registryID=registryID;
                    out[n].vendor=vendor.unsignedShortValue;
                    strlcpy(out[n++].name,(name ?: @"HID game controller").UTF8String,256);
                }
                CFRelease(device);
            }
            IOObjectRelease(it);
        }
        return n;
    }
}
