/**
 * Looking Glass
 * Copyright © 2017-2026 The Looking Glass Authors
 * https://looking-glass.io
 *
 * This program is free software; you can redistribute it and/or modify it
 * under the terms of the GNU General Public License as published by the Free
 * Software Foundation; either version 2 of the License, or (at your option)
 * any later version.
 *
 * This program is distributed in the hope that it will be useful, but WITHOUT
 * ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
 * FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
 * more details.
 *
 * You should have received a copy of the GNU General Public License along
 * with this program; if not, write to the Free Software Foundation, Inc., 59
 * Temple Place, Suite 330, Boston, MA 02111-1307 USA
 */

/* The direct input sink: virtual HID devices (IOHIDUserDevice) with the
 * Windows LGInput driver's report descriptor (idd/LGInput/HIDReports.cpp) and
 * its report splitting (idd/LGInput/ipc/CInputPipeClient.cpp). Windows turns
 * each top-level collection into its own device; macOS keeps one service per
 * device, where the relative mouse's (idle) buttons overrode the absolute
 * mouse's, so every top-level collection gets its own device here. Creating
 * them needs the com.apple.developer.hid.virtual.device entitlement. */

#import <Foundation/Foundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/hid/IOHIDKeys.h>
#include <mach/mach_time.h>
#include <stdatomic.h>

#include "interface/inputsink.h"
#include "common/debug.h"

// IOKit/hid/IOHIDUserDevice.h is not in the SDK; the functions are exported.
typedef struct __IOHIDUserDevice * IOHIDUserDeviceRef;
typedef IOReturn (^IOHIDUserDeviceSetReportBlock)(IOHIDReportType type,
    uint32_t reportID, const uint8_t * report, CFIndex reportLength);
IOHIDUserDeviceRef IOHIDUserDeviceCreateWithProperties(CFAllocatorRef allocator,
    CFDictionaryRef properties, IOOptionBits options);
void IOHIDUserDeviceSetDispatchQueue(IOHIDUserDeviceRef device,
    dispatch_queue_t queue);
void IOHIDUserDeviceRegisterSetReportBlock(IOHIDUserDeviceRef device,
    IOHIDUserDeviceSetReportBlock block);
void IOHIDUserDeviceActivate(IOHIDUserDeviceRef device);
void IOHIDUserDeviceCancel(IOHIDUserDeviceRef device);
IOReturn IOHIDUserDeviceHandleReportWithTimeStamp(IOHIDUserDeviceRef device,
    uint64_t timestamp, const uint8_t * report, CFIndex reportLength);

enum
{
  REPORT_MOUSE_ABSOLUTE = 1,
  REPORT_MOUSE_RELATIVE = 2,
  REPORT_KEYBOARD       = 3,
  REPORT_CONSUMER       = 4
};

static const uint8_t ABSOLUTE_DESCRIPTOR[] =
{
  // Absolute mouse, report ID 1.
  0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x85, REPORT_MOUSE_ABSOLUTE,
  0x09, 0x01, 0xA1, 0x00,
  0x05, 0x09, 0x19, 0x01, 0x29, 0x20, 0x15, 0x00, 0x25, 0x01,
  0x75, 0x01, 0x95, 0x20, 0x81, 0x02,             // 32 buttons
  0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x15, 0x00, 0x26, 0xFF, 0x7F,
  0x75, 0x10, 0x95, 0x02, 0x81, 0x02,             // X, Y 0..32767
  0x09, 0x38, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01,
  0x81, 0x06,                                     // wheel
  0xC0, 0xC0,
};

static const uint8_t RELATIVE_DESCRIPTOR[] =
{
  // Relative mouse, report ID 2.
  0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x85, REPORT_MOUSE_RELATIVE,
  0x09, 0x01, 0xA1, 0x00,
  0x05, 0x09, 0x19, 0x01, 0x29, 0x20, 0x15, 0x00, 0x25, 0x01,
  0x75, 0x01, 0x95, 0x20, 0x81, 0x02,             // 32 buttons
  0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x16, 0x00, 0x80, 0x26, 0xFF, 0x7F,
  0x75, 0x10, 0x95, 0x02, 0x81, 0x06,             // dX, dY int16
  0x09, 0x38, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01,
  0x81, 0x06,                                     // wheel
  0xC0, 0xC0,
};

static const uint8_t KEYBOARD_DESCRIPTOR[] =
{
  // Keyboard, report ID 3.
  0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, 0x85, REPORT_KEYBOARD,
  0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01,
  0x75, 0x01, 0x95, 0x08, 0x81, 0x02,             // modifiers
  0x95, 0x01, 0x75, 0x08, 0x81, 0x03,             // reserved
  0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x95, 0x05, 0x75, 0x01,
  0x91, 0x02,                                     // LEDs
  0x95, 0x01, 0x75, 0x03, 0x91, 0x03,
  0x05, 0x07, 0x19, 0x00, 0x2A, 0xE7, 0x00, 0x15, 0x00, 0x26, 0xE7, 0x00,
  0x75, 0x08, 0x95, 0x06, 0x81, 0x00,             // 6 keys
  0xC0,

  // Consumer control, report ID 4.
  0x05, 0x0C, 0x09, 0x01, 0xA1, 0x01, 0x85, REPORT_CONSUMER,
  0x19, 0x00, 0x2A, 0xFF, 0x03, 0x15, 0x00, 0x26, 0xFF, 0x03,
  0x75, 0x10, 0x95, 0x01, 0x81, 0x00,
  0xC0,
};

#pragma pack(push, 1)
struct MouseAbsoluteReport { uint8_t id; uint32_t buttons; uint16_t x, y; int8_t wheel; };
struct MouseRelativeReport { uint8_t id; uint32_t buttons; int16_t x, y; int8_t wheel; };
struct KeyboardReport      { uint8_t id, modifiers, reserved, keys[6]; };
struct ConsumerReport      { uint8_t id; uint16_t usage; };
#pragma pack(pop)

#define WHEEL_MIN (-127)

enum { DEV_ABSOLUTE, DEV_RELATIVE, DEV_KEYBOARD, DEV_COUNT };

static const struct
{
  const uint8_t * descriptor;
  size_t          size;
  const char    * name;
}
DEVICES[DEV_COUNT] =
{
  { ABSOLUTE_DESCRIPTOR, sizeof(ABSOLUTE_DESCRIPTOR), "Looking Glass Tablet"   },
  { RELATIVE_DESCRIPTOR, sizeof(RELATIVE_DESCRIPTOR), "Looking Glass Mouse"    },
  { KEYBOARD_DESCRIPTOR, sizeof(KEYBOARD_DESCRIPTOR), "Looking Glass Keyboard" },
};

static IOHIDUserDeviceRef device[DEV_COUNT];
static uint64_t           state;
static _Atomic(int)       leds = -1;
static uint16_t           consumerUsage = UINT16_MAX;
// Num Lock and Scroll Lock have no state in macOS (0x53 is the keypad Clear
// key there) and it never lights their LEDs, so the client's lock-key sync
// tapped Num Lock every lease period forever, and each tap closed menus and
// dialogs. Those two keys stop here and toggle LEDs kept by this sink.
#define LED_NUM_LOCK    0x01
#define LED_SCROLL_LOCK 0x04
static uint8_t            lockLEDs, lockHeld;
static bool               absUsed;
static uint16_t           absX, absY;

static bool submit(int dev, const void * report, size_t size)
{
  return IOHIDUserDeviceHandleReportWithTimeStamp(device[dev],
      mach_absolute_time(), report, size) == kIOReturnSuccess;
}

bool inputSink_init(void)
{
  dispatch_queue_t queue =
    dispatch_queue_create("io.looking-glass.hid", DISPATCH_QUEUE_SERIAL);
  for (int i = 0; i < DEV_COUNT; ++i)
  {
    NSDictionary * properties =
    @{
      @kIOHIDReportDescriptorKey :
        [NSData dataWithBytes:DEVICES[i].descriptor length:DEVICES[i].size],
      @kIOHIDVendorIDKey      : @0x1af4,
      @kIOHIDProductIDKey     : @(0x4c47 + i),
      @kIOHIDManufacturerKey  : @"Looking Glass",
      @kIOHIDProductKey       : @(DEVICES[i].name),
      @kIOHIDTransportKey     : @"Virtual",
    };
    device[i] = IOHIDUserDeviceCreateWithProperties(kCFAllocatorDefault,
        (__bridge CFDictionaryRef)properties, 0);
    if (!device[i])
    {
      DEBUG_WARN("Direct input unavailable: could not create the virtual HID "
          "devices (needs com.apple.developer.hid.virtual.device)");
      inputSink_free();
      return false;
    }
    IOHIDUserDeviceSetDispatchQueue(device[i], queue);
  }

  IOHIDUserDeviceRegisterSetReportBlock(device[DEV_KEYBOARD],
      ^IOReturn(IOHIDReportType type, uint32_t reportID,
        const uint8_t * report, CFIndex length)
      {
        // keyboard LED output report: [id] leds, or leds alone
        if (type == kIOHIDReportTypeOutput && length >= 1)
        {
          if (reportID == REPORT_KEYBOARD && length >= 2 &&
              report[0] == REPORT_KEYBOARD)
            atomic_store(&leds, report[1] & 0x1f);
          else if (reportID == REPORT_KEYBOARD || reportID == 0)
            atomic_store(&leds, report[length - 1] & 0x1f);
        }
        return kIOReturnSuccess;
      });
  for (int i = 0; i < DEV_COUNT; ++i)
    IOHIDUserDeviceActivate(device[i]);
  state = 1;
  DEBUG_INFO("Direct input     : virtual HID devices");
  return true;
}

void inputSink_free(void)
{
  for (int i = 0; i < DEV_COUNT; ++i)
  {
    if (!device[i])
      continue;
    IOHIDUserDeviceCancel(device[i]);
    CFRelease(device[i]);
    device[i] = NULL;
  }
  state = 0;
}

uint64_t inputSink_state(void)
{
  return state;
}

bool inputSink_reset(void)
{
  if (!state)
    return false;
  // buttons are per report: release the absolute ones where the pointer is
  const struct MouseAbsoluteReport abs =
    { .id = REPORT_MOUSE_ABSOLUTE, .x = absX, .y = absY };
  const struct MouseRelativeReport rel = { .id = REPORT_MOUSE_RELATIVE };
  const struct KeyboardReport      kbd = { .id = REPORT_KEYBOARD };
  const struct ConsumerReport      con = { .id = REPORT_CONSUMER };
  consumerUsage = 0;
  lockHeld      = 0;
  return (!absUsed || submit(DEV_ABSOLUTE, &abs, sizeof(abs))) &&
    submit(DEV_RELATIVE, &rel, sizeof(rel)) &&
    submit(DEV_KEYBOARD, &kbd, sizeof(kbd)) &&
    submit(DEV_KEYBOARD, &con, sizeof(con));
}

bool inputSink_mouseRelative(int32_t dx, int32_t dy, int32_t wheel,
    uint32_t buttons)
{
  do
  {
    struct MouseRelativeReport r =
    {
      .id      = REPORT_MOUSE_RELATIVE,
      .buttons = buttons,
      .x       = dx > INT16_MAX ? INT16_MAX : dx < INT16_MIN ? INT16_MIN : dx,
      .y       = dy > INT16_MAX ? INT16_MAX : dy < INT16_MIN ? INT16_MIN : dy,
      .wheel   = wheel > INT8_MAX ? INT8_MAX : wheel < WHEEL_MIN ? WHEEL_MIN :
                 wheel,
    };
    if (!submit(DEV_RELATIVE, &r, sizeof(r)))
      return false;
    dx    -= r.x;
    dy    -= r.y;
    wheel -= r.wheel;
  }
  while (dx || dy || wheel);
  return true;
}

bool inputSink_mouseAbsolute(uint16_t x, uint16_t y, int32_t wheel,
    uint32_t buttons)
{
  do
  {
    struct MouseAbsoluteReport r =
    {
      .id      = REPORT_MOUSE_ABSOLUTE,
      .buttons = buttons,
      .x       = x,
      .y       = y,
      .wheel   = wheel > INT8_MAX ? INT8_MAX : wheel < WHEEL_MIN ? WHEEL_MIN :
                 wheel,
    };
    if (!submit(DEV_ABSOLUTE, &r, sizeof(r)))
      return false;
    wheel -= r.wheel;
  }
  while (wheel);
  absUsed = true;
  absX    = x;
  absY    = y;
  return true;
}

bool inputSink_keyboard(uint8_t modifiers, const uint8_t keys[6])
{
  // mute and volume keys go out as consumer usages, as LGInput sends them
  struct KeyboardReport r = { .id = REPORT_KEYBOARD, .modifiers = modifiers };
  uint16_t consumer = 0;
  unsigned n = 0;
  uint8_t held = 0;
  for (unsigned i = 0; i < 6; ++i)
    switch (keys[i])
    {
      case 0x53: held |= LED_NUM_LOCK;    break;
      case 0x47: held |= LED_SCROLL_LOCK; break;
      case 0x7f: if (!consumer) consumer = 0xe2; break;
      case 0x80: if (!consumer) consumer = 0xe9; break;
      case 0x81: if (!consumer) consumer = 0xea; break;
      default:   r.keys[n++] = keys[i];          break;
    }
  lockLEDs ^= held & ~lockHeld;
  lockHeld  = held;

  if (!submit(DEV_KEYBOARD, &r, sizeof(r)))
    return false;
  if (consumer == consumerUsage)
    return true;
  const struct ConsumerReport c = { .id = REPORT_CONSUMER, .usage = consumer };
  if (!submit(DEV_KEYBOARD, &c, sizeof(c)))
    return false;
  consumerUsage = consumer;
  return true;
}

bool inputSink_keyboardLEDs(uint8_t * out)
{
  // macOS sends the LED report only when Caps Lock changes: until then the
  // LEDs are off, so the client's sync still gets an answer
  if (!state)
    return false;
  const int value = atomic_load(&leds);
  *out = (uint8_t)(((value < 0 ? 0 : value) &
        ~(LED_NUM_LOCK | LED_SCROLL_LOCK)) | lockLEDs);
  return true;
}
