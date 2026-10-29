// Keeps a virtual display alive for the Looking Glass host to capture.
// Kept separate from the host so a host restart never removes the display
// from under WindowServer.
//
//   lg-vdisplay [width height refresh [main]]

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic) dispatch_queue_t queue;
@property (retain, nonatomic) NSString * name;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int serialNum;
@property (copy, nonatomic) void (^terminationHandler)(void *, void *);
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height
  refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic) unsigned int hiDPI;
@property (retain, nonatomic) NSArray * modes;
@end

@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

// Must match the lookup in the SCK capture backend
#define LG_VDISPLAY_VENDOR  0x4c47
#define LG_VDISPLAY_PRODUCT 0x0001

static void makeMain(CGDirectDisplayID display)
{
  if (CGDisplayIsMain(display))
    return;

  // the main display is the one at the global origin; move every other
  // display to the left of it
  CGDirectDisplayID displays[16];
  uint32_t count = 0;
  CGGetOnlineDisplayList(16, displays, &count);

  CGDisplayConfigRef config;
  if (CGBeginDisplayConfiguration(&config) != kCGErrorSuccess)
    return;

  int32_t x = 0;
  for (uint32_t i = 0; i < count; ++i)
    if (displays[i] != display)
    {
      x -= (int32_t)CGDisplayPixelsWide(displays[i]);
      CGConfigureDisplayOrigin(config, displays[i], x, 0);
    }
  CGConfigureDisplayOrigin(config, display, 0, 0);

  if (CGCompleteDisplayConfiguration(config, kCGConfigureForSession) !=
      kCGErrorSuccess)
    NSLog(@"failed to make the virtual display the main display");
}

int main(int argc, char * argv[])
{
  @autoreleasepool
  {
    const unsigned width   = argc > 3 ? atoi(argv[1]) : 1920;
    const unsigned height  = argc > 3 ? atoi(argv[2]) : 1080;
    const unsigned refresh = argc > 3 ? atoi(argv[3]) : 144;

    CGVirtualDisplayDescriptor * desc = [[CGVirtualDisplayDescriptor alloc] init];
    desc.queue             = dispatch_get_main_queue();
    desc.name              = @"Looking Glass";
    desc.maxPixelsWide     = width;
    desc.maxPixelsHigh     = height;
    desc.sizeInMillimeters = CGSizeMake(531, 299); // ~24" 16:9
    desc.vendorID          = LG_VDISPLAY_VENDOR;
    desc.productID         = LG_VDISPLAY_PRODUCT;
    desc.serialNum         = 1;
    desc.terminationHandler = ^(void * a, void * b)
    {
      NSLog(@"virtual display terminated");
      exit(1);
    };

    CGVirtualDisplay * display = [[CGVirtualDisplay alloc] initWithDescriptor:desc];
    if (!display)
    {
      NSLog(@"failed to create the virtual display");
      return 1;
    }

    CGVirtualDisplaySettings * settings = [[CGVirtualDisplaySettings alloc] init];
    settings.hiDPI = 0;
    settings.modes = @[[[CGVirtualDisplayMode alloc]
      initWithWidth:width height:height refreshRate:refresh]];
    if (![display applySettings:settings])
    {
      NSLog(@"failed to apply %ux%u@%u", width, height, refresh);
      return 1;
    }

    NSLog(@"virtual display %u: %ux%u@%u", display.displayID, width, height,
        refresh);

    // give WindowServer a moment to bring the display online
    if (argc > 4 && atoi(argv[4]))
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
        dispatch_get_main_queue(), ^{ makeMain(display.displayID); });

    dispatch_main();
  }
}
