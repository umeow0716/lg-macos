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

#include "common/cpuinfo.h"

#include <stdio.h>
#include <sys/sysctl.h>

bool cpuInfo_get(char * model, size_t modelSize, int * procs, int * cores,
  int * sockets)
{
  if (model && sysctlbyname("machdep.cpu.brand_string", model, &modelSize,
        NULL, 0) != 0)
    snprintf(model, modelSize, "Unknown");

  int value;
  size_t size = sizeof(value);
  if (procs)
    *procs = sysctlbyname("hw.logicalcpu", &value, &size, NULL, 0) == 0 ?
      value : 0;

  size = sizeof(value);
  if (cores)
    *cores = sysctlbyname("hw.physicalcpu", &value, &size, NULL, 0) == 0 ?
      value : 0;

  if (sockets)
    *sockets = 1;

  return true;
}
