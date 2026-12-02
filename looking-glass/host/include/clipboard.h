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

#ifndef _H_LG_HOST_CLIPBOARD_
#define _H_LG_HOST_CLIPBOARD_

#include <stdbool.h>
#include <lgmp/host.h>

/* Clipboard sync over LGMP (KVMFR_FEATURE_CLIPBOARD), as the Windows IDD
 * provides it, bridged to the macOS general pasteboard. */

/* Allocates the queue, streams and status memory; call before the frame
 * buffers take the rest of the shared memory. */
bool clipboard_setup(PLGMPHost host);
bool clipboard_start(void);
/* Stops the worker and frees everything; call before lgmpHostFree. */
void clipboard_shutdown(void);

#endif
