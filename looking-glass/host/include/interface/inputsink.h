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

#ifndef _H_LG_HOST_INPUTSINK_
#define _H_LG_HOST_INPUTSINK_

#include <stdbool.h>
#include <stdint.h>

/* The guest side of direct input: a virtual HID device, the role the IDD's
 * LGInput driver plays on Windows. Absolute positions are 0..32767 over the
 * captured display. All calls come from the input thread. */

bool inputSink_init(void);
void inputSink_free(void);

/* Changes whenever the device is recreated (clients re-claim). */
uint64_t inputSink_state(void);

bool inputSink_reset(void);
bool inputSink_mouseRelative(int32_t dx, int32_t dy, int32_t wheel,
    uint32_t buttons);
bool inputSink_mouseAbsolute(uint16_t x, uint16_t y, int32_t wheel,
    uint32_t buttons);
bool inputSink_keyboard(uint8_t modifiers, const uint8_t keys[6]);
bool inputSink_keyboardLEDs(uint8_t * leds);

#endif
