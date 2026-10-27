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

#include "interface/platform.h"
#include "common/debug.h"
#include "common/option.h"
#include "common/stringutils.h"
#include "common/thread.h"

#include <ctype.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <errno.h>
#include <pwd.h>
#include <unistd.h>
#include <sys/utsname.h>
#include <sys/sysctl.h>
#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>

struct app
{
  const char * executable;
  char * dataPath;
  char * osVersion;
};

struct app app = { 0 };

int main(int argc, char * argv[])
{
  // initialize for DEBUG_* macros
  debug_init();

  app.executable = argv[0];

  struct passwd * pw = getpwuid(getuid());
  alloc_sprintf(&app.dataPath, "%s/", pw->pw_dir);

  int result = app_main(argc, argv);

  free(app.dataPath);
  free(app.osVersion);
  return result;
}

void sigHandler(int signo)
{
  DEBUG_INFO("SIGINT");
  app_quit(LG_HOST_EXIT_USER);
}

bool app_init(void)
{
  signal(SIGINT , sigHandler);
  signal(SIGTERM, sigHandler);
  return true;
}

const char * os_getExecutable(void)
{
  return app.executable;
}

const char * os_getDataPath(void)
{
  return app.dataPath;
}

bool os_getAndClearPendingActivationRequest(void)
{
  // TODO
  return false;
}

bool os_blockScreensaver(void)
{
  return false;
}

void os_showMessage(const char * caption, const char * msg)
{
  DEBUG_INFO("%s: %s", caption, msg);
}

bool os_hasSetCursorPos(void)
{
  return false;
}

void os_setCursorPos(int x, int y)
{
}

KVMFROS os_getKVMFRType(void)
{
  return KVMFR_OS_OSX;
}

const char * os_getOSName(void)
{
  if (app.osVersion)
    return app.osVersion;

  char version[64] = "unknown", build[64] = "";
  size_t size = sizeof(version);
  sysctlbyname("kern.osproductversion", version, &size, NULL, 0);
  size = sizeof(build);
  sysctlbyname("kern.osversion", build, &size, NULL, 0);

  struct utsname utsname;
  uname(&utsname);
  alloc_sprintf(&app.osVersion, "macOS %s (%s), kernel: %s %s on %s",
      version, build, utsname.sysname, utsname.release, utsname.machine);
  return app.osVersion;
}

const uint8_t * os_getUUID(void)
{
  static uint8_t uuid[16];
  static bool valid = false;
  if (valid)
    return uuid;

  io_service_t platform = IOServiceGetMatchingService(kIOMainPortDefault,
      IOServiceMatching("IOPlatformExpertDevice"));
  if (!platform)
    return NULL;

  CFStringRef str = IORegistryEntryCreateCFProperty(platform,
      CFSTR(kIOPlatformUUIDKey), kCFAllocatorDefault, 0);
  IOObjectRelease(platform);
  if (!str)
    return NULL;

  char text[64];
  if (CFStringGetCString(str, text, sizeof(text), kCFStringEncodingASCII))
  {
    unsigned n = 0;
    for (const char * p = text; *p && n < 32; ++p)
    {
      if (!isxdigit(*p))
        continue;
      const unsigned v = isdigit(*p) ? *p - '0' : (tolower(*p) - 'a' + 10);
      uuid[n / 2] = (n & 1) ? (uuid[n / 2] | v) : (v << 4);
      ++n;
    }
    valid = n == 32;
  }
  CFRelease(str);
  return valid ? uuid : NULL;
}
