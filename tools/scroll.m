#import <ApplicationServices/ApplicationServices.h>
#include <stdlib.h>
#include <unistd.h>
// Fast up/down wheel scrolling at the screen centre for N seconds.
int main(int argc, char **argv) {
  double secs = argc > 1 ? atof(argv[1]) : 10;
  CGWarpMouseCursorPosition(CGPointMake(960, 540));
  int steps = (int)(secs * 100);
  for (int i = 0; i < steps; i++) {
    int dir = ((i / 40) & 1) ? 1 : -1;
    CGEventRef e = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 1, dir * 60);
    CGEventPost(kCGHIDEventTap, e); CFRelease(e); usleep(10000);
  }
  return 0; }
