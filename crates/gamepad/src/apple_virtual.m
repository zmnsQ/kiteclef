// System-wide gamepad output requires Apple's virtual HID entitlement on the
// executable that owns the session. System creation and report delivery remain
// authoritative even if a signature declares the entitlement.
#import <Foundation/Foundation.h>
#import <Security/SecTask.h>
#import <IOKit/hid/IOHIDKeys.h>
#import <IOKit/hidsystem/IOHIDUserDevice.h>
#import <mach/mach_time.h>

bool rd_virtual_pad_permitted(void) {
    SecTaskRef task = SecTaskCreateFromSelf(NULL);
    if (!task) return false;
    CFTypeRef value = SecTaskCopyValueForEntitlement(task, CFSTR("com.apple.developer.hid.virtual.device"), NULL);
    bool allowed = value && CFEqual(value, kCFBooleanTrue);
    if (value) CFRelease(value);
    CFRelease(task);
    return allowed;
}

// One joystick collection. No keyboard, pointer, vendor-defined reports or
// force-feedback endpoint. Field order matches the encoder in apple_virtual.rs.
static const uint8_t descriptor[] = {
    0x05, 0x01, 0x09, 0x05, 0xa1, 0x01,       // Generic Desktop / Game Pad
    0x05, 0x09, 0x19, 0x01, 0x29, 0x0b,       // 11 face, shoulder and system buttons
    0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x0b, 0x81, 0x02,
    0x95, 0x05, 0x81, 0x03,                   // padding to 16 bits
    0x05, 0x01, 0x09, 0x39,                   // hat: 0 north, 7 northwest, 8 neutral
    0x15, 0x00, 0x25, 0x07, 0x35, 0x00, 0x46, 0x3b, 0x01, 0x65, 0x14,
    0x75, 0x04, 0x95, 0x01, 0x81, 0x42, 0x81, 0x03,
    0x65, 0x00, 0x35, 0x00, 0x45, 0x00,
    0x09, 0x30, 0x09, 0x31, 0x09, 0x33, 0x09, 0x34, // X, Y, Rx, Ry
    0x16, 0x00, 0x80, 0x26, 0xff, 0x7f, 0x75, 0x10, 0x95, 0x04, 0x81, 0x02,
    0x09, 0x32, 0x09, 0x35,                   // independent analog triggers, Z and Rz
    0x15, 0x00, 0x26, 0xff, 0x00, 0x75, 0x08, 0x95, 0x02, 0x81, 0x02, 0xc0
};

void *rd_virtual_pad_create(uint8_t slot) {
    if (slot >= 4 || !rd_virtual_pad_permitted()) return NULL;
    @autoreleasepool {
        NSDictionary *properties = @{
            @kIOHIDReportDescriptorKey: [NSData dataWithBytes:descriptor length:sizeof(descriptor)],
            @kIOHIDProductKey: [NSString stringWithFormat:@"Kiteclef Virtual Gamepad %u", slot + 1],
            @kIOHIDManufacturerKey: @"Kiteclef",
            @kIOHIDTransportKey: @"Virtual",
            @kIOHIDSerialNumberKey: NSUUID.UUID.UUIDString
        };
        IOHIDUserDeviceRef pad = IOHIDUserDeviceCreateWithProperties(NULL, (__bridge CFDictionaryRef)properties, 0);
        if (pad) {
            IOHIDUserDeviceSetDispatchQueue(pad, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
            IOHIDUserDeviceActivate(pad);
        }
        return (void *)pad;
    }
}

bool rd_virtual_pad_report(void *pad, const uint8_t *report) {
    return IOHIDUserDeviceHandleReportWithTimeStamp(pad, mach_absolute_time(), report, 13) == kIOReturnSuccess;
}

void rd_virtual_pad_release(void *pad) {
    IOHIDUserDeviceCancel(pad);
    CFRelease(pad);
}
