#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
// Borderless window at the bottom-left screen corner showing a 16-bit frame
// counter as 16 blocks of 8x8 px (white = 1), advanced on every display-link
// frame: a capture-order probe (the host decodes it from the captured frame).
@interface V : NSView @end
@implementation V { CADisplayLink *l; CALayer *b[16]; unsigned n; }
- (void)viewDidMoveToWindow { self.wantsLayer = YES; self.layer.backgroundColor = NSColor.blackColor.CGColor;
  for (int i = 0; i < 16; i++) { b[i] = [CALayer layer]; b[i].frame = CGRectMake(i * 8, 0, 8, 8); [self.layer addSublayer:b[i]]; }
  l = [self displayLinkWithTarget:self selector:@selector(tick:)];
  l.preferredFrameRateRange = CAFrameRateRangeMake(144, 144, 144); [l addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes]; }
- (void)tick:(CADisplayLink *)d { n++; [CATransaction begin]; [CATransaction setDisableActions:YES];
  for (int i = 0; i < 16; i++) b[i].backgroundColor = ((n >> (15 - i)) & 1) ? NSColor.whiteColor.CGColor : NSColor.blackColor.CGColor;
  [CATransaction commit]; }
@end
int main(int argc, char **argv) { @autoreleasepool {
  double secs = argc > 1 ? atof(argv[1]) : 60;
  NSApplication *app = NSApplication.sharedApplication; app.activationPolicy = NSApplicationActivationPolicyAccessory;
  NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 128, 8) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
  w.level = NSScreenSaverWindowLevel; w.ignoresMouseEvents = YES; w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary;
  w.contentView = [V new]; [w setFrameOrigin:NSZeroPoint]; [w orderFrontRegardless];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, secs * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ exit(0); });
  [app run]; } }
