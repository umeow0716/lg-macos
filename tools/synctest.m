#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include <stdlib.h>
// Cross-queue ordering test: queue A clears a small texture to value i (after
// heavy work), signals event i; queue B waits for i and copies the texture to
// a buffer; the CPU checks the copy holds i. Stale = dependency broken.
int main(int argc, char **argv) { @autoreleasepool {
  int iters = argc > 1 ? atoi(argv[1]) : 2000;
  int mode = argc > 2 ? atoi(argv[2]) : 0; // 0 MTLEvent, 1 MTLSharedEvent, 2 same queue, 3 CPU wait for A, 4 MTLFence-free: shared event wait value only
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
  id<MTLCommandQueue> qa = [dev newCommandQueue], qb = mode == 2 ? qa : [dev newCommandQueue];
  MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
  td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead; td.storageMode = MTLStorageModePrivate;
  id<MTLTexture> t = [dev newTextureWithDescriptor:td];
  MTLTextureDescriptor *bd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4096 height:4096 mipmapped:NO];
  bd.usage = MTLTextureUsageRenderTarget; bd.storageMode = MTLStorageModePrivate;
  id<MTLTexture> big = [dev newTextureWithDescriptor:bd];
  id<MTLBuffer> out = [dev newBufferWithLength:4 * 1024 options:MTLResourceStorageModeShared];
  id<MTLEvent> ev = mode == 1 ? [dev newSharedEvent] : [dev newEvent];
  __block int stale = 0, done = 0;
  NSMutableArray *pending = [NSMutableArray array];
  for (int i = 1; i <= iters; i++) {
    id<MTLCommandBuffer> a = [qa commandBuffer];
    for (int k = 0; k < 4; k++) {
      MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
      rp.colorAttachments[0].texture = big; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore; rp.colorAttachments[0].clearColor = MTLClearColorMake(k / 4.0, 0, 0, 1);
      [[a renderCommandEncoderWithDescriptor:rp] endEncoding];
    }
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = t; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake((i & 255) / 255.0, ((i >> 8) & 255) / 255.0, 0, 1);
    [[a renderCommandEncoderWithDescriptor:rp] endEncoding];
    if (mode < 2) [a encodeSignalEvent:ev value:i];
    [a commit];
    if (mode == 5) { id<MTLCommandBuffer> s2 = [qa commandBuffer]; [s2 encodeSignalEvent:ev value:i]; [s2 commit]; }
    if (mode == 3) [a waitUntilCompleted];
    id<MTLCommandBuffer> b = [qb commandBuffer];
    if (mode < 2 || mode == 5) [b encodeWaitForEvent:ev value:i];
    id<MTLBlitCommandEncoder> bl = [b blitCommandEncoder];
    [bl copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(1,1,1)
             toBuffer:out destinationOffset:(i % 1024) * 4 destinationBytesPerRow:4 destinationBytesPerImage:4];
    [bl endEncoding];
    const int want = i;
    [b addCompletedHandler:^(id<MTLCommandBuffer> cb) {
      const uint8_t *p = (const uint8_t *)out.contents + (want % 1024) * 4;
      int got = p[0] | (p[1] << 8);
      if ((int16_t)(got - (want & 0xffff)) < 0) { if (__sync_add_and_fetch(&stale, 1) <= 20) printf("stale: want %d got %d\n", want, got); }
      __sync_add_and_fetch(&done, 1);
    }];
    [b commit];
    [pending addObject:b];
    if (pending.count > 512) { [pending[0] waitUntilCompleted]; [pending removeObjectAtIndex:0]; }
  }
  for (id<MTLCommandBuffer> b in pending) [b waitUntilCompleted];
  usleep(100000);
  printf("mode %d: %d/%d stale\n", mode, stale, done);
  return 0; } }
