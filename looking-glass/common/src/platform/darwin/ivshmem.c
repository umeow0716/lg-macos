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

// The ivshmem-plain BAR2 is published by IVSHMEM.kext (LGIVSHMEM) and mapped
// through its user client as memory type 0.

#include "common/ivshmem.h"
#include "common/debug.h"
#include "common/option.h"

#include <stdlib.h>
#include <string.h>
#include <IOKit/IOKitLib.h>

struct IVSHMEMInfo
{
  io_connect_t      connect;
  mach_vm_address_t address;
  mach_vm_size_t    size;
};

void ivshmemOptionsInit(void)
{
  struct Option options[] =
  {
    {
      .module         = "os",
      .name           = "shmDevice",
      .description    = "The IVSHMEM device to use (index of the LGIVSHMEM service)",
      .type           = OPTION_TYPE_INT,
      .value.x_int    = 0
    },
    {0}
  };

  option_register(options);
}

bool ivshmemInit(struct IVSHMEM * dev)
{
  return true;
}

bool ivshmemOpen(struct IVSHMEM * dev)
{
  return ivshmemOpenDev(dev, NULL);
}

bool ivshmemOpenDev(struct IVSHMEM * dev, const char * shmDev)
{
  (void)shmDev;
  DEBUG_ASSERT(dev);
  dev->opaque = NULL;

  io_iterator_t iter;
  if (IOServiceGetMatchingServices(kIOMainPortDefault,
        IOServiceMatching("LGIVSHMEM"), &iter) != KERN_SUCCESS)
  {
    DEBUG_ERROR("Failed to enumerate LGIVSHMEM services");
    return false;
  }

  const int want = option_get_int("os", "shmDevice");
  io_service_t service;
  for (int i = 0; (service = IOIteratorNext(iter)) && i < want; ++i)
    IOObjectRelease(service);
  IOObjectRelease(iter);

  if (!service)
  {
    DEBUG_ERROR("IVSHMEM device %d not found, is IVSHMEM.kext loaded?", want);
    return false;
  }

  struct IVSHMEMInfo info = { 0 };
  kern_return_t kr = IOServiceOpen(service, mach_task_self(), 0, &info.connect);
  IOObjectRelease(service);
  if (kr != KERN_SUCCESS)
  {
    DEBUG_ERROR("IOServiceOpen failed: 0x%x", kr);
    return false;
  }

  // The BAR is uncached by MTRR, so a copyback mapping ends up uncached too
  // (~20 MB/s); write-combining takes frame copies to GB/s.
  kr = IOConnectMapMemory64(info.connect, 0, mach_task_self(), &info.address,
      &info.size, kIOMapAnywhere | kIOMapWriteCombineCache);
  if (kr != KERN_SUCCESS)
  {
    DEBUG_ERROR("IOConnectMapMemory64 failed: 0x%x", kr);
    IOServiceClose(info.connect);
    return false;
  }

  DEBUG_INFO("IVSHMEM Size     : %llu MiB", info.size >> 20);

  dev->opaque = malloc(sizeof(info));
  memcpy(dev->opaque, &info, sizeof(info));
  dev->size = info.size;
  dev->mem  = (void *)info.address;
  return true;
}

void ivshmemClose(struct IVSHMEM * dev)
{
  DEBUG_ASSERT(dev);
  struct IVSHMEMInfo * info = dev->opaque;
  if (!info)
    return;

  IOConnectUnmapMemory64(info->connect, 0, mach_task_self(), info->address);
  IOServiceClose(info->connect);
  free(info);

  dev->mem    = NULL;
  dev->size   = 0;
  dev->opaque = NULL;
}

void ivshmemFree(struct IVSHMEM * dev)
{
}

bool ivshmemHasDMA(struct IVSHMEM * dev)
{
  return false;
}

int ivshmemGetDMABuf(struct IVSHMEM * dev, uint64_t offset, uint64_t size)
{
  return -1;
}
