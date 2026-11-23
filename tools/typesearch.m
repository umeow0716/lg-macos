#import <ApplicationServices/ApplicationServices.h>
#import <AppKit/AppKit.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>
// Focus Activity Monitor's search field (cmd-F), type a word, then delete it
// one character at a time; prints each key's uptime (ns) for latency analysis.
static void key(CGKeyCode code, CGEventFlags flags, const char *what) {
  CGEventRef d = CGEventCreateKeyboardEvent(NULL, code, true), u = CGEventCreateKeyboardEvent(NULL, code, false);
  CGEventSetFlags(d, flags); CGEventSetFlags(u, flags);
  printf("%llu %s\n", clock_gettime_nsec_np(CLOCK_UPTIME_RAW), what); fflush(stdout);
  CGEventPost(kCGHIDEventTap, d); CGEventPost(kCGHIDEventTap, u); CFRelease(d); CFRelease(u);
}
int main(int argc, char **argv) { @autoreleasepool {
  const char *word = argc > 1 ? argv[1] : "kern";
  double gap = argc > 2 ? atof(argv[2]) : 1.5;
  for (NSRunningApplication *a in [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.ActivityMonitor"])
    [a activateWithOptions:NSApplicationActivateAllWindows];
  usleep(800000);
  key(3, kCGEventFlagMaskCommand, "cmd-f");
  usleep(500000);
  static const CGKeyCode codes[26] = {0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6};
  for (const char *c = word; *c; c++) { char w[16]; snprintf(w, sizeof(w), "type-%c", *c); key(codes[*c - 'a'], 0, w); usleep(gap * 1e6); }
  for (const char *c = word; *c; c++) { key(51, 0, "delete"); usleep(gap * 1e6); }
  return 0; } }
