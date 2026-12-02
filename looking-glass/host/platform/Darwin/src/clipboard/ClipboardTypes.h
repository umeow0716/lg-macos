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

// The pieces of the IDD clipboard plumbing (idd/LGCommon/CClipboardChannel.h,
// idd/LGCommon/Seq.h, idd/LGIdd/transport/IClipboardSource.h) that the LGMP
// clipboard transport depends on. On macOS the "Helper" endpoint is the
// pasteboard bridge in the host process itself.

#pragma once

#include <LGProtocol/KVMFRClipboard.h>

#include <stddef.h>
#include <stdint.h>
#include <time.h>
#include <type_traits>

// common/debug.h is C only (its time.h helpers do not build as C++), so
// declare the logger it wraps; the level values match enum DebugLevel.
extern "C" void debug_level(int level, const char * file, unsigned int line,
  const char * function, const char * format, ...)
  __attribute__((format (printf, 5, 6)));

#define CLIPBOARD_LOG(level, fmt, ...) \
  debug_level(level, __FILE_NAME__, __LINE__, __FUNCTION__, fmt, ##__VA_ARGS__)
#define DEBUG_INFO(fmt, ...)  CLIPBOARD_LOG(1, fmt, ##__VA_ARGS__)
#define DEBUG_WARN(fmt, ...)  CLIPBOARD_LOG(2, fmt, ##__VA_ARGS__)
#define DEBUG_ERROR(fmt, ...) CLIPBOARD_LOG(3, fmt, ##__VA_ARGS__)

// Windows ERROR_DEVICE_NOT_CONNECTED: the cancel token the IDD uses when an
// endpoint goes away. The client treats any nonzero token as an error code.
static constexpr uint32_t CLIPBOARD_ERROR_DISCONNECTED = 1167;
// Windows ERROR_INVALID_DATA: the clipboard changed or a format is gone.
static constexpr uint32_t CLIPBOARD_ERROR_INVALID_DATA = 13;

enum class ClipboardChannelResult
{
  ACCEPTED,
  BUSY,
  FAILED,
};

struct ClipboardChannelWrite
{
  KVMFRClipboardMessage record = {};
  const void *          data   = nullptr;
};

class IClipboardTarget
{
public:
  virtual ~IClipboardTarget() = default;

  // Client-to-Helper records. Called from the transport worker while it
  // holds its lock: implementations must not call back into the transport.
  // BUSY consumes nothing; the transport retries the exact records.
  virtual ClipboardChannelResult SendClipboard(
    const KVMFRClipboardMessage& record, const uint8_t * data) = 0;
  virtual ClipboardChannelResult SendClipboardBatch(
    const ClipboardChannelWrite * records, size_t count, size_t& accepted) = 0;

  // A Helper-to-client record that returned BUSY can now be retried.
  virtual void ClipboardReceiveReady() = 0;
  virtual void ClipboardFailed() = 0;
};

namespace Seq
{
  template<typename T>
  T Next(T value)
  {
    static_assert(std::is_integral<T>::value &&
      std::is_unsigned<T>::value && !std::is_same<T, bool>::value,
      "sequence type must be an unsigned integer");

    const T next = value + static_cast<T>(1);
    return next ? next : static_cast<T>(1);
  }

  template<typename T>
  T Inc(T& value)
  {
    value = Next(value);
    return value;
  }
}

static inline uint64_t ClipboardNowMs()
{
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}
