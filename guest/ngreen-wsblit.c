// Keep WindowServer's software compositor from rendering tiles in parallel
// (see NootedGreen kern.ngwsblit): for each new WindowServer, ask the kernel
// to raise SkyLight's in-flight blit counter.
#include <libproc.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/sysctl.h>
#include <unistd.h>

// Tahoe 25G229: unslid shared cache base and SkyLight's inFlightBlitOps.
#define CACHE_BASE        0x7ff800000000ULL
#define IN_FLIGHT_BLIT_OPS 0x7ff843c02c94ULL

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

int main(void)
{
  uint64_t start = 0;
  if (syscall(SYS_shared_region_check_np, &start) || !start)
  {
    fprintf(stderr, "no shared region\n");
    return 1;
  }
  const uint64_t address = IN_FLIGHT_BLIT_OPS - CACHE_BASE + start;

  pid_t done = 0;
  for (;;)
  {
    pid_t ws = findWindowServer();
    if (ws > 0 && ws != done)
    {
      uint64_t args[2] = { (uint64_t)ws, address };
      if (sysctlbyname("kern.ngwsblit", NULL, NULL, args, sizeof(args)) == 0)
      {
        printf("WindowServer %d: serial blits\n", ws);
        fflush(stdout);
        done = ws;
      }
    }
    sleep(1);
  }
}
