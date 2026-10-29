// Every display in this VM is software composited, and CoreAnimation's
// software renderer asserts (CA::OGL::Context::push_surface) when a flattened
// layer reuses the cached surface it is rendering into, as ScreenCaptureKit
// capture does. For each new WindowServer, have the kernel (NootedGreen
// kern.ngwsblit, which stores 0x00010000 at an address) set CoreAnimation
// debug option 166, CA_DISABLE_FLATTEN_SURFACE_REUSE: byte 166 of
// ca_debug_options, read at render time.
#include <libproc.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/sysctl.h>
#include <unistd.h>

// Tahoe 25G229: unslid shared cache base and QuartzCore's ca_debug_options.
#define CACHE_BASE        0x7ff800000000ULL
#define CA_DEBUG_OPTIONS  0x7ff84383b870ULL

static pid_t findWindowServer(void)
{
  pid_t pids[4096];
  int n = proc_listallpids(pids, sizeof(pids)) ;
  for (int i = 0; i < n; ++i)
  {
    char name[64];
    if (proc_name(pids[i], name, sizeof(name)) > 0 && !strcmp(name, "WindowServer"))
      return pids[i];
  }
  return 0;
}

int main(int argc, char **argv)
{
  // Byte offsets that receive the 0x00010000 store: option = offset + 2.
  uint64_t start = 0;
  if (syscall(SYS_shared_region_check_np, &start) || !start)
  {
    fprintf(stderr, "no shared region\n");
    return 1;
  }

  pid_t done = 0;
  for (;;)
  {
    pid_t ws = findWindowServer();
    if (ws > 0 && ws != done)
    {
      for (int i = 1; i < argc; ++i)
      {
        const uint64_t offset = strtoull(argv[i], NULL, 0);
        uint64_t args[2] = { (uint64_t)ws, CA_DEBUG_OPTIONS + offset - CACHE_BASE + start };
        if (sysctlbyname("kern.ngwsblit", NULL, NULL, args, sizeof(args)) == 0)
          printf("WindowServer %d: CA debug option %llu on\n", ws, offset + 2);
      }
      fflush(stdout);
      done = ws;
    }
    sleep(1);
  }
}
