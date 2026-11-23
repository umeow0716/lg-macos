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

#ifndef _H_LG_HOST_INPUT_
#define _H_LG_HOST_INPUT_

#include <stdbool.h>
#include <lgmp/host.h>

/* Direct input over LGMP (KVMFR_FEATURE_INPUT), as the Windows IDD provides
 * it: the status queue plus one client-to-host stream per client. */

/* Allocates the queue, streams and status memory; call before the frame
 * buffers take the rest of the shared memory. */
bool input_setup(PLGMPHost host);
bool input_start(void);
/* Stops the worker and frees everything; call before lgmpHostFree. */
void input_shutdown(void);

#endif
