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

// ScreenCaptureKit capture for macOS guests. The capture target is the
// virtual display published by lg-vdisplay (or, failing that, the main
// display), so the guest renders a desktop of the requested size and refresh
// rate even without a physical connector.

#include <dlfcn.h>
#include <mach/mach_time.h>
#import <Foundation/Foundation.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#include <IOKit/IOKitLib.h>
#include <LGProtocol/LGMPConfig.h>

#include "interface/capture.h"
#include "interface/platform.h"
#include "common/debug.h"
#include "common/event.h"
#include "common/option.h"
#include "common/thread.h"
#include "common/time.h"
#include "common/util.h"
#include "common/framebuffer.h"

// from common/rects.h, whose common/types.h clashes with MacTypes' Point/Rect
bool rectsBufferToFramebuffer(const KVMFRFrameDamageRect * rects, int count,
  int bpp, KVMFRFrameBuffer * frame, int dstPitch, int height,
  const uint8_t * src, int srcPitch);
int rectsMergeOverlapping(KVMFRFrameDamageRect * rects, int count);

#include <stdatomic.h>
#include <string.h>
#include <unistd.h>

// Must match lg-vdisplay
#define LG_VDISPLAY_VENDOR  0x4c47
#define LG_VDISPLAY_PRODUCT 0x0001

#define SCK_MAX_DIRTY_RECTS 256

// Damage accumulated since some point; full = everything.
struct Damage
{
  KVMFRFrameDamageRect rects[SCK_MAX_DIRTY_RECTS];
  unsigned count;
  bool     full;
};

@interface LGStreamOutput : NSObject <SCStreamOutput, SCStreamDelegate>
@end

struct sck
{
  CaptureGetPointerBuffer  getPointerBufferFn;
  CapturePostPointerBuffer postPointerBufferFn;

  CGDirectDisplayID  displayID;
  SCStream         * stream;
  LGStreamOutput   * output;
  dispatch_queue_t   queue;

  LGEvent          * frameEvent;
  _Atomic(bool)      stopped;
  _Atomic(bool)      failed;

  // latest delivered frame, guarded by lock
  NSLock           * lock;
  CVPixelBufferRef   latest;
  CVPixelBufferRef   current;

  unsigned width, height, pitch, dataHeight;
  unsigned formatVer;

  LGThread * pointerThread;

  // SCK's dirty rects of the pending frame, accumulated over frames replaced
  // before capture.
  KVMFRFrameDamageRect latestRects[SCK_MAX_DIRTY_RECTS];
  unsigned latestCount;
  bool     latestFull;
  // Per IVSHMEM frame buffer: everything that changed since that buffer was
  // last written, so each buffer always ends up a complete image whatever
  // order the app fills them in and whatever frames it fails to post. And the
  // damage not yet delivered to the client, reported with the next frame.
  struct Damage bufferDamage[LGMP_Q_FRAME_LEN];
  struct Damage unsent;

  // On a software-composited display (QEMU's virtio display) the stream
  // delivers nothing at all; poll with screenshots until it does.
  SCContentFilter       * filter;
  SCStreamConfiguration * config;
  dispatch_source_t       pollTimer;
  _Atomic(bool)           streamAlive;
  _Atomic(bool)           polling;

  // GPU copy straight into IVSHMEM, as the Windows D12 backend does with
  // OpenExistingHeapFromAddress: each frame buffer's data area is wrapped in
  // a no-copy MTLBuffer and the captured IOSurface is blitted into it.
  id<MTLDevice>          device;
  id<MTLCommandQueue>    commandQueue;
  CVMetalTextureCacheRef textureCache;
  NSMutableDictionary  * frameBuffers; // data address -> MTLBuffer
  bool                   gpuCopy;     // usable, until a test or copy fails
  bool                   gpuTested;
  bool                   stamp;
};


static struct sck * this = NULL;

static void damageAdd(struct Damage * d, const KVMFRFrameDamageRect * rects,
    unsigned count, bool full)
{
  if (d->full)
    return;
  if (full || d->count + count > SCK_MAX_DIRTY_RECTS)
  {
    d->full  = true;
    d->count = 0;
    return;
  }
  memcpy(d->rects + d->count, rects, count * sizeof(*rects));
  d->count = (unsigned)rectsMergeOverlapping(d->rects, (int)(d->count + count));
}

static void damageAll(void)
{
  for (int i = 0; i < LGMP_Q_FRAME_LEN; ++i)
    this->bufferDamage[i] = (struct Damage){ .full = true };
  this->unsent = (struct Damage){ .full = true };
}

// rects == NULL: the whole frame changed (or SCK said nothing)
static void setLatest(CVPixelBufferRef buffer, NSArray * rects)
{
  CVPixelBufferRetain(buffer);
  const int width  = (int)CVPixelBufferGetWidth (buffer);
  const int height = (int)CVPixelBufferGetHeight(buffer);
  [this->lock lock];
  if (this->latest)
    CVPixelBufferRelease(this->latest);
  else
  {
    // the previous frame was captured: start a new damage list
    this->latestCount = 0;
    this->latestFull  = false;
  }
  this->latest = buffer;
  if (!rects || rects.count == 0 ||
      this->latestCount + rects.count > SCK_MAX_DIRTY_RECTS)
    this->latestFull = true;
  else if (!this->latestFull)
    for (NSDictionary * dict in rects)
    {
      CGRect r;
      if (![dict isKindOfClass:[NSDictionary class]] ||
          !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)dict, &r))
      {
        this->latestFull = true;
        break;
      }
      r = CGRectIntersection(CGRectIntegral(r), CGRectMake(0, 0, width, height));
      if (CGRectIsEmpty(r))
        continue;
      this->latestRects[this->latestCount++] = (KVMFRFrameDamageRect){
        .x = (uint32_t)r.origin.x, .y = (uint32_t)r.origin.y,
        .width = (uint32_t)r.size.width, .height = (uint32_t)r.size.height };
    }
  [this->lock unlock];

  lgSignalEvent(this->frameEvent);
}

// Debug (sck:stamp): lgtools/counter in the guest draws a 16-bit counter as
// 8x8 blocks in the bottom-left corner of the screen; decode it to check the
// order of the captured content. Returns -1 when there is no probe.
static int decodeProbe(const uint8_t * base, size_t pitch, unsigned height)
{
  if (height < 8)
    return -1;
  const uint32_t * row = (const uint32_t *)(base + (size_t)(height - 4) * pitch);
  unsigned v = 0;
  for (unsigned bit = 0; bit < 16; ++bit)
  {
    const uint32_t px = row[bit * 8 + 4];
    const unsigned g = (px >> 8) & 0xff;
    if (g > 64 && g < 192)
      return -1;
    v = (v << 1) | (g >= 192);
  }
  return (int)v;
}

// logs when the probe goes backwards; where = which stage saw it
static void checkProbe(const char * where, int * last, unsigned * backs, int v)
{
  if (v < 0)
    return;
  if (*last >= 0 && (int16_t)(v - *last) < 0)
  {
    ++*backs;
    DEBUG_WARN("probe backwards at %s: %d after %d (%u so far)",
        where, v, *last, *backs);
  }
  *last = v;
}

@implementation LGStreamOutput

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample
  ofType:(SCStreamOutputType)type
{
  if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sample))
    return;

  CFArrayRef attachments =
    CMSampleBufferGetSampleAttachmentsArray(sample, false);
  if (!attachments || CFArrayGetCount(attachments) == 0)
    return;

  NSDictionary * info = (__bridge NSDictionary *)
    CFArrayGetValueAtIndex(attachments, 0);
  NSNumber * status = info[SCStreamFrameInfoStatus];

  // any callback, idle included, means the stream works
  atomic_store(&this->streamAlive, true);

  // frame delivery statistics every 5 s, with the longest gap between
  // complete frames: stalls show up as a large gap
  static unsigned counts[8];
  static uint64_t statsStart, lastComplete, maxGap;
  const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  if (!statsStart)
    statsStart = now;
  counts[status ? (status.integerValue & 7) : 7]++;
  if (status && status.integerValue == SCFrameStatusComplete)
  {
    if (lastComplete && now - lastComplete > maxGap)
      maxGap = now - lastComplete;
    lastComplete = now;
  }
  if (now - statsStart >= 5000000000ULL)
  {
    DEBUG_INFO("SCK 5s: complete=%u (%.1f fps) idle=%u max gap %llu ms",
        counts[SCFrameStatusComplete],
        counts[SCFrameStatusComplete] * 1e9 / (now - statsStart),
        counts[SCFrameStatusIdle], maxGap / 1000000);
    memset(counts, 0, sizeof(counts));
    statsStart = now;
    maxGap = 0;
  }

  if (!status || status.integerValue != SCFrameStatusComplete)
    return;

  CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(sample);
  if (!buffer)
    return;

  if (this->stamp)
  {
    // frame order as SCK delivers it: backwards here = SCK/WindowServer
    static CMTime lastPTS;
    const CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
    if (CMTIME_IS_VALID(lastPTS) && CMTimeCompare(pts, lastPTS) <= 0)
      DEBUG_WARN("SCK PTS not increasing: %.6f after %.6f",
          CMTimeGetSeconds(pts), CMTimeGetSeconds(lastPTS));
    lastPTS = pts;

    CVPixelBufferRef buf = CMSampleBufferGetImageBuffer(sample);
    if (buf && CVPixelBufferLockBaseAddress(buf, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess)
    {
      static int last = -1;
      static unsigned backs;
      const unsigned before = backs;
      IOSurfaceRef surf = CVPixelBufferGetIOSurface(buf);
      const int v = decodeProbe(CVPixelBufferGetBaseAddress(buf),
          CVPixelBufferGetBytesPerRow(buf), (unsigned)CVPixelBufferGetHeight(buf));
      // sampled content hash (every 16th pixel of every 4th row, skipping
      // the probe and stamp rows) to see when the picture actually changes
      uint32_t hash = 2166136261u;
      {
        const uint8_t * base = CVPixelBufferGetBaseAddress(buf);
        const size_t bpr = CVPixelBufferGetBytesPerRow(buf);
        const unsigned h = (unsigned)CVPixelBufferGetHeight(buf);
        const unsigned w = (unsigned)CVPixelBufferGetWidth(buf);
        for (unsigned y = 8; y + 8 < h; y += 4)
        {
          const uint32_t * row = (const uint32_t *)(base + y * bpr);
          for (unsigned x = 0; x < w; x += 16)
            hash = (hash ^ row[x]) * 16777619u;
        }
      }
      checkProbe("SCK delivery", &last, &backs, v);

      // recent deliveries: surface, its seed, the probe and the PTS
      static struct { uint32_t id, seed; int v; double pts; } ring[16];
      static unsigned ri;
      ring[ri++ % 16] = (typeof(ring[0])){ surf ? IOSurfaceGetID(surf) : 0,
        surf ? IOSurfaceGetSeed(surf) : 0, v, CMTimeGetSeconds(pts) };
      if (backs != before)
        for (unsigned k = ri > 16 ? ri - 16 : 0; k < ri; ++k)
          DEBUG_WARN("  #%u surface %u seed %u probe %d pts %.6f", k,
              ring[k % 16].id, ring[k % 16].seed, ring[k % 16].v,
              ring[k % 16].pts);
      CVPixelBufferUnlockBaseAddress(buf, kCVPixelBufferLock_ReadOnly);

      // per-frame record for pacing/latency analysis: arrival (uptime ns),
      // WindowServer display time, probe, dirty rect count and area
      static FILE * csv;
      if (!csv && (csv = fopen("/tmp/lg-frames.csv", "w")))
        fprintf(csv, "arrival_ns,display_ns,probe,dirty,area,hash\n");
      if (csv)
      {
        NSArray * rects = info[SCStreamFrameInfoDirtyRects];
        double area = 0;
        if ([rects isKindOfClass:[NSArray class]])
          for (NSDictionary * dict in rects)
          {
            CGRect r;
            if ([dict isKindOfClass:[NSDictionary class]] &&
                CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)dict, &r))
              area += r.size.width * r.size.height;
          }
        NSNumber * display = info[SCStreamFrameInfoDisplayTime];
        static mach_timebase_info_data_t tb;
        if (!tb.denom)
          mach_timebase_info(&tb);
        fprintf(csv, "%llu,%llu,%d,%u,%.0f,%08x\n", now,
            display ? display.unsignedLongLongValue * tb.numer / tb.denom : 0ULL,
            v, [rects isKindOfClass:[NSArray class]] ? (unsigned)rects.count : 0, area, hash);
      }
    }
  }

  NSArray * dirty = info[SCStreamFrameInfoDirtyRects];
  setLatest(buffer, [dirty isKindOfClass:[NSArray class]] ? dirty : nil);
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error
{
  DEBUG_ERROR("Capture stream stopped: %s",
      error.localizedDescription.UTF8String);
  atomic_store(&this->failed, true);
  lgSignalEvent(this->frameEvent);
}

@end

static const char * sck_getName(void)
{
  return "ScreenCaptureKit";
}

static void sck_initOptions(void)
{
  struct Option options[] =
  {
    {
      .module         = "sck",
      .name           = "refresh",
      .description    = "Maximum capture rate in frames per second (0 = display rate)",
      .type           = OPTION_TYPE_INT,
      .value.x_int    = 0
    },
    {
      .module         = "sck",
      .name           = "showsCursor",
      .description    = "Let SCK draw the cursor (test: may avoid a separate capture render)",
      .type           = OPTION_TYPE_BOOL,
      .value.x_bool   = false
    },
    {
      .module         = "sck",
      .name           = "stamp",
      .description    = "Debug: stamp a frame counter into the top-left corner",
      .type           = OPTION_TYPE_BOOL,
      .value.x_bool   = false
    },
    {
      .module         = "sck",
      .name           = "damage",
      .description    = "Copy and report only SCK's dirty rects (they can miss changes)",
      .type           = OPTION_TYPE_BOOL,
      .value.x_bool   = false
    },
    {
      .module         = "sck",
      .name           = "kernelCursor",
      .description    = "Take the cursor from NootedYellow's NYCursor service when present",
      .type           = OPTION_TYPE_BOOL,
      .value.x_bool   = true
    },
    {
      .module         = "sck",
      .name           = "gpuCopy",
      .description    = "Copy frames into IVSHMEM with the GPU (falls back to the CPU)",
      .type           = OPTION_TYPE_BOOL,
      .value.x_bool   = true
    },
    {0}
  };

  option_register(options);
}

static CGDirectDisplayID findVirtualDisplay(void)
{
  CGDirectDisplayID displays[16];
  uint32_t count = 0;

  // lg-vdisplay may still be starting: wait for it on the first start only.
  // A capture restart (display resized) would otherwise freeze the client for
  // 5 s whenever the main display is captured.
  static bool waited = false;
  const int retries = waited ? 1 : 50;
  waited = true;
  for (int retry = 0; retry < retries; ++retry)
  {
    CGGetOnlineDisplayList(16, displays, &count);
    for (uint32_t i = 0; i < count; ++i)
      if (CGDisplayVendorNumber(displays[i]) == LG_VDISPLAY_VENDOR &&
          CGDisplayModelNumber (displays[i]) == LG_VDISPLAY_PRODUCT &&
          CGDisplayPixelsWide  (displays[i]) > 1)
        return displays[i];
    if (retry + 1 < retries)
      usleep(100000);
  }

  DEBUG_WARN("lg-vdisplay is not running, capturing the main display");
  return CGMainDisplayID();
}

static SCDisplay * findDisplay(CGDirectDisplayID id)
{
  __block SCDisplay * found = nil;
  LGEvent * done = lgCreateEvent(false, 0);

  // the display can take a moment to appear in the shareable content
  for (int retry = 0; retry < 50 && !found; ++retry)
  {
    [SCShareableContent getShareableContentWithCompletionHandler:
      ^(SCShareableContent * content, NSError * error)
      {
        if (error)
          DEBUG_ERROR("getShareableContent: %s",
              error.localizedDescription.UTF8String);
        for (SCDisplay * display in content.displays)
          if (display.displayID == id)
            found = display;
        lgSignalEvent(done);
      }];
    lgWaitEvent(done, TIMEOUT_INFINITE);
    lgResetEvent(done);
    if (!found)
      usleep(100000);
  }

  lgFreeEvent(done);
  return found;
}

static int pointerThread(void * opaque);

static bool sck_create(
  CaptureGetPointerBuffer  getPointerBufferFn,
  CapturePostPointerBuffer postPointerBufferFn,
  unsigned                 frameBuffers)
{
  DEBUG_ASSERT(!this);
  this = calloc(1, sizeof(*this));
  this->getPointerBufferFn  = getPointerBufferFn;
  this->postPointerBufferFn = postPointerBufferFn;
  this->frameEvent          = lgCreateEvent(true, 0);
  this->lock                = [[NSLock alloc] init];
  this->queue               = dispatch_queue_create("lg.sck",
      dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
        QOS_CLASS_USER_INTERACTIVE, 0));

  // AppKit is needed for NSCursor; this process never shows any UI
  [NSApplication sharedApplication];
  return true;
}

static bool sck_init(void * ivshmemBase, unsigned * alignSize)
{
  @autoreleasepool
  {
    this->displayID = findVirtualDisplay();
    SCDisplay * display = findDisplay(this->displayID);
    if (!display)
    {
      DEBUG_ERROR("The virtual display is not capturable, is the screen "
          "recording permission granted?");
      return false;
    }

    const unsigned refresh = option_get_int("sck", "refresh");
    this->width  = (unsigned)CGDisplayPixelsWide(display.displayID);
    this->height = (unsigned)CGDisplayPixelsHigh(display.displayID);

    SCContentFilter * filter = [[SCContentFilter alloc]
      initWithDisplay:display excludingWindows:@[]];

    SCStreamConfiguration * config = [[SCStreamConfiguration alloc] init];
    config.width                = this->width;
    config.height               = this->height;
    // 0 = no limit: frames come at the display's own (vblank) pace. A 1/144 s
    // floor drops frames whose vblank lands a hair early (~128 of 144 fps).
    config.minimumFrameInterval = refresh ? CMTimeMake(1, refresh) : kCMTimeZero;
    config.pixelFormat          = kCVPixelFormatType_32BGRA;
    config.showsCursor          = option_get_bool("sck", "showsCursor");
    config.queueDepth           = 4;

    this->output = [[LGStreamOutput alloc] init];
    this->stream = [[SCStream alloc] initWithFilter:filter
      configuration:config delegate:this->output];

    NSError * error = nil;
    if (![this->stream addStreamOutput:this->output
        type:SCStreamOutputTypeScreen sampleHandlerQueue:this->queue
        error:&error])
    {
      DEBUG_ERROR("addStreamOutput: %s", error.localizedDescription.UTF8String);
      return false;
    }

    atomic_store(&this->stopped, false);
    atomic_store(&this->failed , false);
    lgResetEvent(this->frameEvent);

    __block bool started = false;
    LGEvent * done = lgCreateEvent(false, 0);
    [this->stream startCaptureWithCompletionHandler:^(NSError * error)
      {
        if (error)
          DEBUG_ERROR("startCapture: %s", error.localizedDescription.UTF8String);
        started = !error;
        lgSignalEvent(done);
      }];
    lgWaitEvent(done, TIMEOUT_INFINITE);
    lgFreeEvent(done);

    if (!started)
      return false;

    this->filter = filter;
    this->config = config;
    atomic_store(&this->streamAlive, false);
    atomic_store(&this->polling, false);
    const uint64_t period = NSEC_PER_SEC / (refresh && refresh < 30 ? refresh : 30);
    this->pollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
        this->queue);
    dispatch_source_set_timer(this->pollTimer,
        dispatch_time(DISPATCH_TIME_NOW, period), period, period / 4);
    dispatch_source_set_event_handler(this->pollTimer, ^{
        if (atomic_load(&this->streamAlive) ||
            atomic_exchange(&this->polling, true))
          return;
        [SCScreenshotManager captureSampleBufferWithFilter:this->filter
          configuration:this->config
          completionHandler:^(CMSampleBufferRef sample, NSError * error)
          {
            CVPixelBufferRef buffer = sample && !error ?
              CMSampleBufferGetImageBuffer(sample) : NULL;
            if (buffer && !atomic_load(&this->stopped))
              setLatest(buffer, nil);
            atomic_store(&this->polling, false);
          }];
      });
    dispatch_resume(this->pollTimer);

    ++this->formatVer;
    DEBUG_INFO("Capture Size     : %u x %u", this->width, this->height);
  }

  // the frame buffers hold whatever an earlier session left there
  damageAll();

  this->gpuCopy = false;
  this->stamp = option_get_bool("sck", "stamp");
  if (option_get_bool("sck", "gpuCopy") && !this->device)
  {
    this->device       = MTLCreateSystemDefaultDevice();
    this->commandQueue = [this->device newCommandQueue];
    if (!this->commandQueue || CVMetalTextureCacheCreate(NULL, NULL,
          this->device, NULL, &this->textureCache) != kCVReturnSuccess)
      this->device = nil;
    this->frameBuffers = [NSMutableDictionary dictionary];
  }
  this->gpuCopy = this->device != nil;
  DEBUG_INFO("GPU copy         : %s", this->gpuCopy ? "enabled" : "disabled");

  *alignSize = 4096;
  return true;
}

// The frame buffer's data area as an MTLBuffer. The app places every data
// area on a page boundary (alignSize 4096) and sizes it in whole pages.
static id<MTLBuffer> gpuFrameBuffer(KVMFRFrameBuffer * frame, size_t size)
{
  uint8_t * data = framebuffer_get_data(frame);
  NSValue * key  = [NSValue valueWithPointer:data];
  id<MTLBuffer> buffer = this->frameBuffers[key];
  if (!buffer && !((uintptr_t)data & 4095) && !(size & 4095))
  {
    buffer = [this->device newBufferWithBytesNoCopy:data length:size
      options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined
      deallocator:nil];
    if (buffer)
      this->frameBuffers[key] = buffer;
  }
  return buffer;
}

// Like d12_heapTest: before the first frame is published, let the GPU write a
// pattern into the frame buffer and check it from the CPU. A failure leaves
// the CPU copy in use for good.
static bool gpuCopyTest(id<MTLBuffer> buffer)
{
  volatile uint32_t * words = buffer.contents;
  words[0] = 0; words[1023] = 0;
  id<MTLCommandBuffer> cmd = [this->commandQueue commandBuffer];
  id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
  [blit fillBuffer:buffer range:NSMakeRange(0, 4096) value:0xA5];
  [blit endEncoding];
  [cmd commit];
  [cmd waitUntilCompleted];
  const bool ok = cmd.status == MTLCommandBufferStatusCompleted &&
    words[0] == 0xA5A5A5A5 && words[1023] == 0xA5A5A5A5;
  DEBUG_INFO("GPU copy test    : %s (status %d, %08x %08x)",
      ok ? "passed" : "failed", (int)cmd.status, words[0], words[1023]);
  return ok;
}


// Debug (sck:stamp): write a frame counter into the top-left corner of every
// frame posted, 16 bits as 8x8 blocks (white = 1) along the first 8 rows, so
// a recording of the client shows which posted frame is on screen.
static void writeStamp(KVMFRFrameBuffer * frame)
{
  static uint16_t counter;
  if (!this->stamp)
    return;
  ++counter;
  uint8_t * data = framebuffer_get_data(frame);
  static int last = -1;
  static unsigned backs;
  checkProbe("IVSHMEM post", &last, &backs,
      decodeProbe(data, this->pitch, this->dataHeight));
  for (unsigned y = 0; y < 8 && y < this->dataHeight; ++y)
  {
    uint32_t * row = (uint32_t *)(data + (size_t)y * this->pitch);
    for (unsigned bit = 0; bit < 16; ++bit)
      for (unsigned x = 0; x < 8; ++x)
        row[bit * 8 + x] = (counter >> (15 - bit)) & 1 ? 0xffffffff : 0xff000000;
  }
}

// rects/count: the regions to copy (count 0 = the whole frame)
static bool gpuCopyFrame(KVMFRFrameBuffer * frame, size_t maxFrameSize,
    const KVMFRFrameDamageRect * rects, int count)
{
  id<MTLBuffer> buffer = gpuFrameBuffer(frame, maxFrameSize);
  if (!buffer)
  {
    DEBUG_WARN("Cannot wrap IVSHMEM in an MTLBuffer, using the CPU copy");
    return false;
  }
  if (!this->gpuTested)
  {
    this->gpuTested = true;
    if (!gpuCopyTest(buffer))
      return false;
  }

  CVMetalTextureRef texture = NULL;
  if (CVMetalTextureCacheCreateTextureFromImage(NULL, this->textureCache,
        this->current, NULL, MTLPixelFormatBGRA8Unorm, this->width,
        this->height, 0, &texture) != kCVReturnSuccess || !texture)
    return false;

  id<MTLCommandBuffer> cmd = [this->commandQueue commandBuffer];
  id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
  const KVMFRFrameDamageRect whole =
    { .x = 0, .y = 0, .width = this->width, .height = this->dataHeight };
  if (!count)
    rects = &whole, count = 1;
  for (const KVMFRFrameDamageRect * r = rects; r < rects + count; ++r)
  {
    if (r->y >= this->dataHeight)
      continue;
    const unsigned height = min(r->height, this->dataHeight - r->y);
    [blit copyFromTexture:CVMetalTextureGetTexture(texture)
      sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(r->x, r->y, 0)
      sourceSize:MTLSizeMake(r->width, height, 1)
      toBuffer:buffer
      destinationOffset:(NSUInteger)r->y * this->pitch + r->x * 4
      destinationBytesPerRow:this->pitch
      destinationBytesPerImage:(NSUInteger)this->pitch * height];
  }
  [blit endEncoding];
  [cmd commit];
  [cmd waitUntilCompleted];
  CFRelease(texture);
  if (cmd.status != MTLCommandBufferStatusCompleted)
  {
    DEBUG_ERROR("GPU copy failed (status %d), using the CPU copy",
        (int)cmd.status);
    return false;
  }
  writeStamp(frame);
  framebuffer_set_write_ptr(frame, (size_t)this->dataHeight * this->pitch);
  return true;
}

static void sck_stop(void)
{
  atomic_store(&this->stopped, true);
  lgSignalEvent(this->frameEvent);

  if (this->pointerThread)
  {
    lgJoinThread(this->pointerThread, NULL);
    this->pointerThread = NULL;
  }
}

static bool sck_deinit(void)
{
  if (this->pollTimer)
  {
    dispatch_source_cancel(this->pollTimer);
    this->pollTimer = nil;
  }
  this->filter = nil;
  this->config = nil;

  if (this->stream)
  {
    LGEvent * done = lgCreateEvent(false, 0);
    [this->stream stopCaptureWithCompletionHandler:^(NSError * error)
      {
        lgSignalEvent(done);
      }];
    lgWaitEvent(done, 1000);
    lgFreeEvent(done);
    this->stream = nil;
    this->output = nil;
  }

  [this->lock lock];
  if (this->latest)
    CVPixelBufferRelease(this->latest);
  this->latest = NULL;
  [this->lock unlock];

  if (this->current)
    CVPixelBufferRelease(this->current);
  this->current = NULL;

  // the IVSHMEM mapping may change before the next init: wrap and test anew
  [this->frameBuffers removeAllObjects];
  this->gpuTested = false;
  return true;
}

static void sck_free(void)
{
  lgFreeEvent(this->frameEvent);
  free(this);
  this = NULL;
}

static CaptureResult sck_capture(
  unsigned frameBufferIndex,
  KVMFRFrameBuffer * frame)
{
  // The stream keeps the size it started with and scales a resized display
  // into it: restart at the new size (checked 4x a second; no run loop for
  // display reconfiguration callbacks here).
  static uint64_t lastSizeCheck;
  const uint64_t now = microtime();
  if (now - lastSizeCheck > 250000)
  {
    lastSizeCheck = now;
    const unsigned w = (unsigned)CGDisplayPixelsWide(this->displayID);
    const unsigned h = (unsigned)CGDisplayPixelsHigh(this->displayID);
    if (w && h && (w != this->width || h != this->height))
    {
      DEBUG_INFO("Display resized %ux%u -> %ux%u, restarting capture",
          this->width, this->height, w, h);
      return CAPTURE_RESULT_REINIT;
    }
  }

  // LGMP pointer memory only exists once the app is capturing for a client
  if (!this->pointerThread &&
      !lgCreateThread("SCKPointer", pointerThread, NULL, &this->pointerThread))
  {
    DEBUG_ERROR("Failed to create the pointer thread");
    return CAPTURE_RESULT_ERROR;
  }

  if (!lgWaitEvent(this->frameEvent, 1000))
    return CAPTURE_RESULT_TIMEOUT;

  if (atomic_load(&this->stopped) || atomic_load(&this->failed))
    return CAPTURE_RESULT_REINIT;

  [this->lock lock];
  CVPixelBufferRef buffer = this->latest;
  this->latest = NULL;
  if (buffer)
  {
    // SCK's dirty rects miss changes (Activity Monitor redraws next to a
    // reported window went unreported, and stayed stale in one buffer while
    // the client alternated between buffers), so by default every frame is a
    // full update; sck:damage uses them as D12 uses DXGI's.
    const bool full = this->latestFull || !this->latestCount ||
      !option_get_bool("sck", "damage");
    for (int i = 0; i < LGMP_Q_FRAME_LEN; ++i)
      damageAdd(&this->bufferDamage[i], this->latestRects, this->latestCount, full);
    damageAdd(&this->unsent, this->latestRects, this->latestCount, full);
  }
  [this->lock unlock];

  if (!buffer)
    return CAPTURE_RESULT_TIMEOUT;

  if (this->current)
    CVPixelBufferRelease(this->current);
  this->current = buffer;
  return CAPTURE_RESULT_OK;
}

static CaptureResult sck_waitFrame(
  unsigned frameBufferIndex,
  CaptureFrame * frame,
  const size_t maxFrameSize)
{
  if (atomic_load(&this->stopped) || !this->current)
    return CAPTURE_RESULT_REINIT;

  const unsigned width  = (unsigned)CVPixelBufferGetWidth (this->current);
  const unsigned height = (unsigned)CVPixelBufferGetHeight(this->current);
  const unsigned pitch  = (unsigned)CVPixelBufferGetBytesPerRow(this->current);

  if (width != this->width || height != this->height || pitch != this->pitch)
  {
    this->width  = width;
    this->height = height;
    this->pitch  = pitch;
    ++this->formatVer;
    damageAll();
  }

  const unsigned maxHeight = maxFrameSize / pitch;
  this->dataHeight = min(maxHeight, height);

  frame->formatVer        = this->formatVer;
  frame->screenWidth      = width;
  frame->screenHeight     = height;
  frame->dataWidth        = width;
  frame->dataHeight       = this->dataHeight;
  frame->frameWidth       = width;
  frame->frameHeight      = height;
  frame->truncated        = maxHeight < height;
  frame->pitch            = pitch;
  frame->stride           = pitch / 4;
  frame->format           = CAPTURE_FMT_BGRA;
  frame->rotation         = CAPTURE_ROT_0;
  frame->damageRectsCount = 0;
  if (!this->unsent.full && this->unsent.count &&
      this->unsent.count <= KVMFR_MAX_DAMAGE_RECTS)
  {
    frame->damageRectsCount = this->unsent.count;
    memcpy(frame->damageRects, this->unsent.rects,
        this->unsent.count * sizeof(*this->unsent.rects));
  }
  return CAPTURE_RESULT_OK;
}

static CaptureResult sck_getFrame(
  unsigned           frameBufferIndex,
  KVMFRFrameBuffer * frame,
  const size_t       maxFrameSize,
  CaptureFrame     * captureFrame)
{
  if (!this->current)
    return CAPTURE_RESULT_REINIT;

  // Copy everything that changed since this buffer was last written (count 0
  // = the whole frame); the frame is posted, so its damage is delivered.
  const bool dump = access("/tmp/lg-dump", F_OK) == 0;
  struct Damage * damage = &this->bufferDamage[frameBufferIndex % LGMP_Q_FRAME_LEN];
  KVMFRFrameDamageRect rects[SCK_MAX_DIRTY_RECTS];
  int count = 0;
  if (!dump && !damage->full && damage->count)
  {
    count = (int)damage->count;
    memcpy(rects, damage->rects, count * sizeof(*rects));
  }
  *damage = (struct Damage){ 0 };
  this->unsent = (struct Damage){ 0 };

  if (this->gpuCopy && !dump)
  {
    @autoreleasepool
    {
      if (gpuCopyFrame(frame, maxFrameSize, rects, count))
        return CAPTURE_RESULT_OK;
    }
    this->gpuCopy = false;
  }

  const size_t size = (size_t)this->dataHeight * this->pitch;
  CVPixelBufferLockBaseAddress(this->current, kCVPixelBufferLock_ReadOnly);
  if (count <= 0 || !rectsBufferToFramebuffer(rects, count, 4, frame,
        (int)this->pitch, (int)this->dataHeight,
        CVPixelBufferGetBaseAddress(this->current), (int)this->pitch))
    framebuffer_write(frame, CVPixelBufferGetBaseAddress(this->current), size);
  writeStamp(frame);
  framebuffer_set_write_ptr(frame, size);
  if (unlink("/tmp/lg-dump") == 0)
  {
    FILE * f = fopen("/tmp/lg-frame.raw", "wb");
    if (f)
    {
      fwrite(CVPixelBufferGetBaseAddress(this->current), 1,
          this->dataHeight * this->pitch, f);
      fclose(f);
    }
    DEBUG_INFO("dumped frame %ux%u pitch %u", this->width, this->dataHeight,
        this->pitch);
  }
  CVPixelBufferUnlockBaseAddress(this->current, kCVPixelBufferLock_ReadOnly);
  return CAPTURE_RESULT_OK;
}

// Cursor ----------------------------------------------------------------------

static bool sendCursorShape(NSCursor * cursor, CapturePointer * pointer)
{
  NSImage * image = cursor.image;
  if (!image)
    return false;

  CGImageRef cg = [image CGImageForProposedRect:NULL context:nil hints:nil];
  if (!cg)
    return false;

  // render at 1x so the shape matches the non-HiDPI virtual display
  const NSSize size   = image.size;
  const unsigned w    = (unsigned)size.width;
  const unsigned h    = (unsigned)size.height;
  const unsigned pitch = w * 4;

  void * data;
  uint32_t bufferSize;
  if (!this->getPointerBufferFn(&data, &bufferSize) || pitch * h > bufferSize)
    return false;

  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef ctx = CGBitmapContextCreate(data, w, h, 8, pitch, cs,
      kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
  CGColorSpaceRelease(cs);
  if (!ctx)
    return false;

  CGContextClearRect(ctx, CGRectMake(0, 0, w, h));
  CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
  CGContextRelease(ctx);

  const NSPoint hot = cursor.hotSpot;
  pointer->shapeUpdate = true;
  pointer->format      = CAPTURE_FMT_COLOR;
  pointer->hx          = (unsigned)hot.x;
  pointer->hy          = (unsigned)hot.y;
  pointer->width       = w;
  pointer->height      = h;
  pointer->pitch       = pitch;
  return true;
}

// WindowServer publishes the cursor location and a seed that changes with the
// cursor image in its shared scoreboard; reading those costs no IPC.
// CGEventCreate and [NSCursor currentSystemCursor] are WindowServer round
// trips, which stall while it is busy with mouse motion (the client's cursor
// then froze for whole seconds), and the cursor object is new on every call,
// so its image never compared equal and the shape was resent every poll.
typedef int      (*SLSMainConnectionIDFn)(void);
typedef CGError  (*SLSGetCurrentCursorLocationFn)(int cid, CGPoint * loc);
typedef uint32_t (*SLSCurrentCursorSeedFn)(void);

// NootedYellow's NYCursor service: the hardware cursor WindowServer drives,
// handed over like Windows hands it to an indirect display driver. Must match
// NYCursorShared in NootedYellow's kern_ndrv_refresh.cpp.
struct NYCursorShared
{
  volatile uint32_t seq; // odd while the kernel writes
  int32_t  x, y;         // top-left of the image
  uint32_t visible;
  uint32_t shapeSerial;
  uint32_t width, height, hotX, hotY;
  uint32_t pixels[256 * 256];
};

// Returns false when the service is missing (the polling loop takes over).
static bool kernelCursorLoop(void)
{
  io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault,
      IOServiceMatching("NYCursor"));
  if (!service)
    return false;
  io_connect_t conn = 0;
  const kern_return_t kr = IOServiceOpen(service, mach_task_self(), 0, &conn);
  IOObjectRelease(service);
  if (kr != KERN_SUCCESS)
    return false;
  mach_vm_address_t addr = 0;
  mach_vm_size_t    size = 0;
  if (IOConnectMapMemory64(conn, 0, mach_task_self(), &addr, &size,
        kIOMapAnywhere) != KERN_SUCCESS || size < sizeof(struct NYCursorShared))
  {
    IOServiceClose(conn);
    return false;
  }
  const volatile struct NYCursorShared * shared = (const void *)addr;
  DEBUG_INFO("Cursor           : NYCursor (event driven)");

  // A capture that includes the cursor (QuickTime or Shift-Cmd-5 recording,
  // screencapture -C) makes WindowServer draw the cursor into the
  // framebuffer: the hardware cursor goes hidden and stops moving, and this
  // stream, which leaves the cursor out, has none either. Follow
  // WindowServer's scoreboard while that lasts. (SLSHardwareCursorActive
  // drops for any capture, this stream's own included.)
  void * sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/"
      "SkyLight", RTLD_LAZY);
  int (*drawnInFramebuffer)(void) = sl ?
    dlsym(sl, "SLCursorIsDrawnInFramebuffer") : NULL;
  SLSMainConnectionIDFn mainConnection = sl ?
    (SLSMainConnectionIDFn)dlsym(sl, "SLSMainConnectionID") : NULL;
  SLSGetCurrentCursorLocationFn cursorLocation = sl ?
    (SLSGetCurrentCursorLocationFn)dlsym(sl, "SLSGetCurrentCursorLocation") :
    NULL;
  SLSCurrentCursorSeedFn cursorSeed = sl ?
    (SLSCurrentCursorSeedFn)dlsym(sl, "SLSCurrentCursorSeed") : NULL;
  if (!mainConnection || !cursorLocation || !cursorSeed)
    drawnInFramebuffer = NULL;
  const int cid = drawnInFramebuffer ? mainConnection() : 0;
  bool soft = false;
  uint32_t softSeed = 0;
  NSPoint softHot = { 0 };
  CGRect bounds = CGRectNull;
  uint64_t boundsTime = 0;

  uint32_t seen = 0, lastShape = 0;
  bool haveShape = false;
  int lastX = INT_MIN, lastY = INT_MIN;
  bool lastVisible = false;
  while (!atomic_load(&this->stopped))
  {
    // in software mode nothing signals a move: poll at 500 Hz
    uint64_t in[2] = { seen, soft ? 2 : 100 }, out = 0;
    uint32_t outCount = 1;
    if (IOConnectCallScalarMethod(conn, 0, in, 2, &out, &outCount) != KERN_SUCCESS)
      break;

    const bool wasSoft = soft;
    soft = drawnInFramebuffer && (drawnInFramebuffer() & 0xff);
    if (soft != wasSoft)
    {
      DEBUG_INFO("Cursor           : %s", soft ?
          "drawn into the framebuffer (capture with cursor), following WindowServer" :
          "NYCursor");
      // resend everything from the source taking over
      haveShape = false;
      softSeed  = 0;
      lastX     = INT_MIN;
    }

    CapturePointer pointer = { 0 };
    if (soft)
    {
      @autoreleasepool
      {
        const uint32_t seed = cursorSeed();
        if (seed != softSeed)
        {
          NSCursor * cursor = [NSCursor currentSystemCursor];
          if (cursor && sendCursorShape(cursor, &pointer))
          {
            softHot  = cursor.hotSpot;
            softSeed = seed;
          }
        }
      }
      const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
      if (now - boundsTime > 1000000000ULL)
      {
        bounds     = CGDisplayBounds(this->displayID);
        boundsTime = now;
      }
      CGPoint loc;
      cursorLocation(cid, &loc);
      const int  x       = (int)(loc.x - bounds.origin.x) - (int)softHot.x;
      const int  y       = (int)(loc.y - bounds.origin.y) - (int)softHot.y;
      const bool visible = CGRectContainsPoint(bounds, loc);
      seen = shared->seq;
      if (x != lastX || y != lastY || visible != lastVisible ||
          pointer.shapeUpdate)
      {
        pointer.positionUpdate = true;
        pointer.x       = x;
        pointer.y       = y;
        pointer.visible = visible;
        lastX = x;
        lastY = y;
        lastVisible = visible;
      }
      if (pointer.positionUpdate || pointer.shapeUpdate)
        this->postPointerBufferFn(&pointer);
      continue;
    }

    struct NYCursorShared now;
    void   * data = NULL;
    uint32_t dataSize = 0;
    for (;;)
    {
      const uint32_t seq = shared->seq;
      if (seq & 1)
        continue;
      __atomic_thread_fence(__ATOMIC_ACQUIRE);
      memcpy(&now, (const void *)shared, offsetof(struct NYCursorShared, pixels));
      pointer.shapeUpdate = false;
      if (now.width && (!haveShape || now.shapeSerial != lastShape) &&
          now.width <= 256 && now.height <= 256 &&
          (data || this->getPointerBufferFn(&data, &dataSize)) &&
          now.width * now.height * 4 <= dataSize)
      {
        memcpy(data, (const void *)shared->pixels, now.width * now.height * 4);
        pointer.shapeUpdate = true;
      }
      __atomic_thread_fence(__ATOMIC_ACQUIRE);
      if (shared->seq == seq)
      {
        seen = seq;
        break;
      }
    }

    if (pointer.shapeUpdate)
    {
      pointer.format = CAPTURE_FMT_COLOR;
      pointer.hx     = now.hotX;
      pointer.hy     = now.hotY;
      pointer.width  = now.width;
      pointer.height = now.height;
      pointer.pitch  = now.width * 4;
      lastShape      = now.shapeSerial;
      haveShape      = true;
    }
    if (now.x != lastX || now.y != lastY || (bool)now.visible != lastVisible ||
        pointer.shapeUpdate)
    {
      pointer.positionUpdate = true;
      pointer.x       = now.x;
      pointer.y       = now.y;
      pointer.visible = now.visible;
      lastX = now.x;
      lastY = now.y;
      lastVisible = now.visible;
    }
    if (pointer.positionUpdate || pointer.shapeUpdate)
      this->postPointerBufferFn(&pointer);
  }

  IOConnectUnmapMemory64(conn, 0, mach_task_self(), addr);
  IOServiceClose(conn);
  return true;
}

static int pointerThread(void * opaque)
{
  if (option_get_bool("sck", "kernelCursor") && kernelCursorLoop())
    return 0;

  void * sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/"
      "SkyLight", RTLD_LAZY);
  SLSMainConnectionIDFn mainConnection = sl ?
    (SLSMainConnectionIDFn)dlsym(sl, "SLSMainConnectionID") : NULL;
  SLSGetCurrentCursorLocationFn cursorLocation = sl ?
    (SLSGetCurrentCursorLocationFn)dlsym(sl, "SLSGetCurrentCursorLocation") :
    NULL;
  SLSCurrentCursorSeedFn cursorSeed = sl ?
    (SLSCurrentCursorSeedFn)dlsym(sl, "SLSCurrentCursorSeed") : NULL;
  if (!mainConnection || !cursorLocation || !cursorSeed)
  {
    DEBUG_ERROR("SkyLight cursor scoreboard functions not found");
    return 0;
  }
  const int cid = mainConnection();

  uint32_t lastSeed = 0;
  NSPoint hotSpot = { 0 };
  int lastX = INT_MIN, lastY = INT_MIN;
  bool lastVisible = false;
  CGRect bounds = CGRectNull;
  uint64_t boundsTime = 0;
  int lastPolledX = INT_MIN, lastPolledY = INT_MIN;
  uint64_t lastMove = 0;

  while (!atomic_load(&this->stopped))
  {
    @autoreleasepool
    {
      CapturePointer pointer = { 0 };

      const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
      if (now - boundsTime > 1000000000ULL)
      {
        bounds     = CGDisplayBounds(this->displayID);
        boundsTime = now;
      }

      CGPoint loc;
      cursorLocation(cid, &loc);
      const int x = (int)(loc.x - bounds.origin.x);
      const int y = (int)(loc.y - bounds.origin.y);
      const bool visible = CGRectContainsPoint(bounds, loc);

      const uint32_t seed = cursorSeed();
      if (seed != lastSeed)
      {
        NSCursor * cursor = [NSCursor currentSystemCursor];
        if (cursor && sendCursorShape(cursor, &pointer))
        {
          hotSpot  = cursor.hotSpot;
          lastSeed = seed;
        }
      }

      if (x != lastX || y != lastY || visible != lastVisible ||
          pointer.shapeUpdate)
      {
        pointer.positionUpdate = true;
        pointer.x       = x - (int)hotSpot.x;
        pointer.y       = y - (int)hotSpot.y;
        pointer.visible = visible;
        lastX = x;
        lastY = y;
        lastVisible = visible;
      }

      if (pointer.positionUpdate || pointer.shapeUpdate)
        this->postPointerBufferFn(&pointer);
    }

    // poll at 1 kHz while the cursor moves, at 50 Hz once it has rested
    if (lastX != lastPolledX || lastY != lastPolledY)
      lastMove = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    lastPolledX = lastX;
    lastPolledY = lastY;
    usleep(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - lastMove < 500000000ULL ?
        1000 : 20000);
  }

  return 0;
}

struct CaptureInterface Capture_SCK =
{
  .shortName    = "SCK",
  .asyncCapture = false,
  .getName      = sck_getName,
  .initOptions  = sck_initOptions,
  .create       = sck_create,
  .init         = sck_init,
  .stop         = sck_stop,
  .deinit       = sck_deinit,
  .free         = sck_free,
  .capture      = sck_capture,
  .waitFrame    = sck_waitFrame,
  .getFrame     = sck_getFrame
};
