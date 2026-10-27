// Minimal Metal work that reaches the render/compute engines without needing
// the shader compiler.
//   metal-rcs clear    render pass that only clears a texture (RCS)
//   metal-rcs compute  empty compute encoder (RCS/CCS)
//   metal-rcs blit     blit fill (BCS, known good)
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

int main(int argc, char * argv[])
{
  @autoreleasepool
  {
    const char * mode = argc > 1 ? argv[1] : "clear";
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev)
    {
      NSArray * all = MTLCopyAllDevices();
      dev = all.firstObject;
    }
    printf("device=%s\n", dev.name.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLCommandBuffer> cb = [queue commandBuffer];

    MTLTextureDescriptor * td = [MTLTextureDescriptor
      texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
      width:256 height:256 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModeManaged;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];

    if (!strcmp(mode, "clear"))
    {
      MTLRenderPassDescriptor * rp = [MTLRenderPassDescriptor renderPassDescriptor];
      rp.colorAttachments[0].texture     = tex;
      rp.colorAttachments[0].loadAction  = MTLLoadActionClear;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      rp.colorAttachments[0].clearColor  = MTLClearColorMake(0.0, 1.0, 0.0, 1.0);
      id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
      [enc endEncoding];
      id<MTLBlitCommandEncoder> sync = [cb blitCommandEncoder];
      [sync synchronizeResource:tex];
      [sync endEncoding];
    }
    else if (!strcmp(mode, "kernel"))
    {
      NSError * err = nil;
      id<MTLLibrary> lib = [dev newLibraryWithSource:
        @"kernel void fill(device uint * out [[buffer(0)]],"
         "                 uint id [[thread_position_in_grid]])"
         "{ out[id] = id * 3u + 7u; }"
        options:nil error:&err];
      if (!lib)
      {
        printf("library: %s\n", err.localizedDescription.UTF8String);
        return 1;
      }
      id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:
        [lib newFunctionWithName:@"fill"] error:&err];
      if (!pso)
      {
        printf("pipeline: %s\n", err.localizedDescription.UTF8String);
        return 1;
      }
      printf("pipeline ok, simd=%lu\n", (unsigned long)pso.threadExecutionWidth);
      id<MTLBuffer> buf = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
      id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:pso];
      [enc setBuffer:buf offset:0 atIndex:0];
      [enc dispatchThreads:MTLSizeMake(1024, 1, 1)
        threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
      [enc endEncoding];
      printf("commit kernel\n");
      fflush(stdout);
      [cb commit];
      [cb waitUntilCompleted];
      const uint32_t * v = buf.contents;
      int bad = 0;
      for (uint32_t i = 0; i < 1024; ++i)
        bad += v[i] != i * 3u + 7u;
      printf("status=%ld v[0]=%u v[1023]=%u %s\n", (long)cb.status, v[0], v[1023],
          bad ? "FAIL" : "PASS");
      return bad != 0;
    }
    else if (!strcmp(mode, "compute"))
    {
      id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
      [enc endEncoding];
    }
    else
    {
      id<MTLBuffer> buf = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
      id<MTLBlitCommandEncoder> enc = [cb blitCommandEncoder];
      [enc fillBuffer:buf range:NSMakeRange(0, 4096) value:0x5a];
      [enc endEncoding];
    }

    printf("commit %s\n", mode);
    fflush(stdout);
    [cb commit];
    [cb waitUntilCompleted];
    printf("status=%ld error=%s\n", (long)cb.status,
        cb.error ? cb.error.localizedDescription.UTF8String : "none");

    if (!strcmp(mode, "clear"))
    {
      uint32_t px = 0;
      [tex getBytes:&px bytesPerRow:256 * 4 fromRegion:MTLRegionMake2D(10, 10, 1, 1)
        mipmapLevel:0];
      printf("pixel=0x%08x %s\n", px, px == 0xff00ff00 ? "PASS" : "FAIL");
    }
  }
  return 0;
}
