// Minimal Metal work that reaches the render/compute engines without needing
// the shader compiler.
//   metal-rcs clear    render pass that only clears a texture (RCS)
//   metal-rcs compute  empty compute encoder (RCS/CCS)
//   metal-rcs blit     blit fill (BCS, known good)
//   metal-rcs kernel   compiled compute kernel
//   metal-rcs draw     compiled vertex/fragment shaders, read back via blit
//   metal-rcs stencil  draw with a cleared depth+stencil attachment
//   metal-rcs depth    draw with a cleared depth attachment
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>

// Find the UMD command buffer by its 3DPRIMITIVE header and dump the
// surrounding dwords for offline decoding (tests/decode-batch.py).
static void dumpBatches(const char * path)
{
  FILE * f = fopen(path, "wb");
  mach_vm_address_t addr = 0;
  int found = 0;
  for (;;)
  {
    mach_vm_size_t size;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object;
    if (mach_vm_region(mach_task_self(), &addr, &size, VM_REGION_BASIC_INFO_64,
          (vm_region_info_t)&info, &count, &object) != KERN_SUCCESS)
      break;
    if ((info.protection & VM_PROT_READ) && size <= (64u << 20))
    {
      // copy instead of dereferencing: some GPU mappings fault on CPU reads
      uint32_t * d = malloc(size);
      mach_vm_size_t got = 0;
      if (d && mach_vm_read_overwrite(mach_task_self(), addr, size,
            (mach_vm_address_t)d, &got) == KERN_SUCCESS)
      {
        for (size_t i = 0; i < got / 4; ++i)
          if ((d[i] & 0xFFFF00F0) == 0x7B000000 && (d[i] & 0xF) >= 5 && (d[i] & 0xF) <= 10)
          {
            size_t start = i > 2048 ? i - 2048 : 0;
            size_t end = i + 64 < got / 4 ? i + 64 : got / 4;
            uint64_t hdr[3] = {addr + start * 4, end - start, i - start};
            fwrite(hdr, sizeof(hdr), 1, f);
            fwrite(d + start, 4, end - start, f);
            ++found;
          }
      }
      free(d);
    }
    addr += size;
  }
  fclose(f);
  printf("dumped %d 3DPRIMITIVE windows to %s\n", found, path);
}

static int runOnce(id<MTLDevice> dev, id<MTLCommandQueue> queue, const char * mode)
{
  @autoreleasepool
  {
    id<MTLCommandBuffer> cb = [queue commandBuffer];

    // FORMAT=rg16f|rgba16f: render target format of loginwindow's first pass.
    const char * fmtName = getenv("FORMAT");
    const MTLPixelFormat rtFormat = !fmtName ? MTLPixelFormatBGRA8Unorm :
      !strcmp(fmtName, "rg16f") ? MTLPixelFormatRG16Float : MTLPixelFormatRGBA16Float;
    MTLTextureDescriptor * td = [MTLTextureDescriptor
      texture2DDescriptorWithPixelFormat:rtFormat
      width:256 height:256 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModeManaged;
    // PADKB=n: allocate n KiB first so the render target lands at another GPU VA.
    id<MTLBuffer> pad = nil;
    if (getenv("PADKB"))
      pad = [dev newBufferWithLength:atoi(getenv("PADKB")) * 1024 options:MTLResourceStorageModeShared];
    (void)pad;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    // LINEAR=1: render into a linear texture over a shared buffer and read it
    // with the CPU, so draw/depth/stencil results do not depend on a blit.
    id<MTLBuffer> lin = nil;
    if (getenv("LINEAR"))
    {
      lin = [dev newBufferWithLength:256 * 256 * 4 options:MTLResourceStorageModeShared];
      memset(lin.contents, 0x5a, 256 * 256 * 4);
      td.storageMode = MTLStorageModeShared;
      tex = [lin newTextureWithDescriptor:td offset:0 bytesPerRow:256 * 4];
    }

    // clear2: the clear and the readback blit in separate command buffers with
    // a CPU wait between them, i.e. without any GPU cross-engine wait.
    const bool clear2 = !strcmp(mode, "clear2");
    if (clear2)
      mode = "clear";
    if (!strcmp(mode, "clear"))
    {
      MTLRenderPassDescriptor * rp = [MTLRenderPassDescriptor renderPassDescriptor];
      rp.colorAttachments[0].texture     = tex;
      rp.colorAttachments[0].loadAction  = MTLLoadActionClear;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      rp.colorAttachments[0].clearColor  = MTLClearColorMake(0.0, 1.0, 0.0, 1.0);
      id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
      [enc endEncoding];
      if (clear2)
      {
        [cb commit];
        [cb waitUntilCompleted];
        printf("clear status=%ld\n", (long)cb.status);
        cb = [queue commandBuffer];
      }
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
    else if (!strcmp(mode, "draw") || !strcmp(mode, "clearcopy") ||
        !strcmp(mode, "stencil") || !strcmp(mode, "depth"))
    {
      // stencil/depth: the draw with a cleared depth-stencil attachment
      // (Depth32Float_Stencil8 with a stencil write, or Depth32Float with a
      // depth test), the kind of pass loginwindow starts with.
      const bool stencil = !strcmp(mode, "stencil"), depth = !strcmp(mode, "depth");
      const bool draw = !strcmp(mode, "draw") || stencil || depth;
      id<MTLTexture> ds = nil;
      if (stencil || depth)
      {
        MTLTextureDescriptor * dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:
          stencil ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatDepth32Float
          width:256 height:256 mipmapped:NO];
        dd.usage = MTLTextureUsageRenderTarget;
        dd.storageMode = MTLStorageModePrivate;
        ds = [dev newTextureWithDescriptor:dd];
      }
      MTLRenderPassDescriptor * rp = [MTLRenderPassDescriptor renderPassDescriptor];
      rp.colorAttachments[0].texture     = tex;
      rp.colorAttachments[0].loadAction  = MTLLoadActionClear;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      rp.colorAttachments[0].clearColor  = MTLClearColorMake(0.0, 1.0, 0.0, 1.0);
      if (ds)
      {
        rp.depthAttachment.texture = ds;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionDontCare;
        rp.depthAttachment.clearDepth = 1.0;
        if (stencil)
        {
          rp.stencilAttachment.texture = ds;
          rp.stencilAttachment.loadAction = MTLLoadActionClear;
          rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
          rp.stencilAttachment.clearStencil = 0;
        }
      }
      id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
      if (draw)
      {
        NSError * err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:
          @"struct V { float4 pos [[position]]; };"
           "vertex V vs(uint id [[vertex_id]])"
           "{ V v; v.pos = float4(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0, 0, 1); return v; }"
           "fragment float4 fs() { return float4(1, 0, 0, 1); }"
          options:nil error:&err];
        MTLRenderPipelineDescriptor * pd = [[MTLRenderPipelineDescriptor alloc] init];
        pd.vertexFunction   = [lib newFunctionWithName:@"vs"];
        pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
        pd.colorAttachments[0].pixelFormat = rtFormat;
        if (ds)
          pd.depthAttachmentPixelFormat = ds.pixelFormat;
        if (stencil)
          pd.stencilAttachmentPixelFormat = ds.pixelFormat;
        id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd
          error:&err];
        if (!pso)
        {
          printf("pipeline: %s\n", err.localizedDescription.UTF8String);
          return 1;
        }
        [enc setRenderPipelineState:pso];
        if (ds)
        {
          MTLDepthStencilDescriptor * dsd = [[MTLDepthStencilDescriptor alloc] init];
          dsd.depthCompareFunction = MTLCompareFunctionLess;
          dsd.depthWriteEnabled = YES;
          if (stencil)
          {
            MTLStencilDescriptor * sd = [[MTLStencilDescriptor alloc] init];
            sd.stencilCompareFunction = MTLCompareFunctionAlways;
            sd.depthStencilPassOperation = MTLStencilOperationReplace;
            dsd.frontFaceStencil = sd;
            dsd.backFaceStencil = sd;
            [enc setStencilReferenceValue:1];
          }
          [enc setDepthStencilState:[dev newDepthStencilStateWithDescriptor:dsd]];
        }
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      }
      [enc endEncoding];
      id<MTLBuffer> out = [dev newBufferWithLength:256 * 256 * 4
        options:MTLResourceStorageModeShared];
      if (lin)
        out = lin;
      else
      {
        id<MTLBlitCommandEncoder> copy = [cb blitCommandEncoder];
        [copy copyFromTexture:tex sourceSlice:0 sourceLevel:0
          sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(256, 256, 1)
          toBuffer:out destinationOffset:0 destinationBytesPerRow:256 * 4
          destinationBytesPerImage:256 * 256 * 4];
        [copy endEncoding];
      }
      printf("commit %s\n", mode);
      fflush(stdout);
      [cb commit];
      [cb waitUntilCompleted];
      const uint32_t want = draw ? 0xffff0000 : 0xff00ff00;
      const uint32_t px = ((const uint32_t *)out.contents)[10 * 256 + 10];
      const uint32_t *all = (const uint32_t *)out.contents;
      unsigned nwant = 0, nuntouched = 0;
      for (unsigned i = 0; i < 256 * 256; i++)
      {
        nwant += all[i] == want;
        nuntouched += all[i] == 0x5a5a5a5a;
      }
      // MAP=1: one character per 8x8 block (block's top-left pixel).
      if (getenv("MAP"))
        for (unsigned y = 0; y < 256; y += 8, putchar('\n'))
          for (unsigned x = 0; x < 256; x += 8)
          {
            const uint32_t v = all[y * 256 + x];
            putchar(v == want ? '#' : v == 0x5a5a5a5a ? '.' : v == 0 ? '0' : 'o');
          }
      printf("status=%ld pixel=0x%08x want=%u untouched=%u %s\n", (long)cb.status, px,
          nwant, nuntouched, px == want ? "PASS" : "FAIL");
      return px != want;
    }
    else if (!strcmp(mode, "vswrite") || !strcmp(mode, "fscount") || !strcmp(mode, "stats"))
    {
      // stats: fscount plus pipeline statistics sampled around the draw.
      const bool stats = !strcmp(mode, "stats");
      // vswrite: vertex shader stores to a buffer, rasterization off.
      // fscount: fragment shader counts its invocations atomically.
      const bool vs = !strcmp(mode, "vswrite");
      NSError * err = nil;
      id<MTLLibrary> lib = [dev newLibraryWithSource:
        @"#include <metal_stdlib>\n using namespace metal;"
         "struct V { float4 pos [[position]]; };"
         "vertex void vsw(uint id [[vertex_id]], device uint * out [[buffer(0)]])"
         "{ out[id] = id + 100u; }"
         "vertex V vs(uint id [[vertex_id]])"
         "{ V v; v.pos = float4(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0, 0, 1); return v; }"
         "fragment float4 fs(device atomic_uint * n [[buffer(0)]])"
         "{ atomic_fetch_add_explicit(n, 1u, memory_order_relaxed); return float4(1, 0, 0, 1); }"
        options:nil error:&err];
      if (!lib)
      {
        printf("library: %s\n", err.localizedDescription.UTF8String);
        return 1;
      }
      MTLRenderPipelineDescriptor * pd = [[MTLRenderPipelineDescriptor alloc] init];
      pd.vertexFunction = [lib newFunctionWithName:vs ? @"vsw" : @"vs"];
      pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
      if (vs)
        pd.rasterizationEnabled = NO;
      else
        pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
      id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
      if (!pso)
      {
        printf("pipeline: %s\n", err.localizedDescription.UTF8String);
        return 1;
      }
      id<MTLBuffer> out = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
      memset(out.contents, 0, 4096);
      MTLRenderPassDescriptor * rp = [MTLRenderPassDescriptor renderPassDescriptor];
      rp.colorAttachments[0].texture     = tex;
      rp.colorAttachments[0].loadAction  = MTLLoadActionClear;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      id<MTLCounterSampleBuffer> samples = nil;
      if (stats)
      {
        MTLCounterSampleBufferDescriptor * sd = [[MTLCounterSampleBufferDescriptor alloc] init];
        for (id<MTLCounterSet> set in dev.counterSets)
          if ([set.name isEqualToString:MTLCommonCounterSetStatistic])
            sd.counterSet = set;
        sd.sampleCount = 2;
        sd.storageMode = MTLStorageModeShared;
        samples = [dev newCounterSampleBufferWithDescriptor:sd error:&err];
        if (!samples)
        {
          printf("counters: %s\n", err.localizedDescription.UTF8String);
          return 1;
        }
      }
      id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
      [enc setRenderPipelineState:pso];
      if (stats)
        [enc sampleCountersInBuffer:samples atSampleIndex:0 withBarrier:YES];
      if (getenv("VIEWPORT"))
      {
        [enc setViewport:(MTLViewport){0, 0, 256, 256, 0, 1}];
        [enc setScissorRect:(MTLScissorRect){0, 0, 256, 256}];
        [enc setCullMode:MTLCullModeNone];
      }
      if (vs)
        [enc setVertexBuffer:out offset:0 atIndex:0];
      else
        [enc setFragmentBuffer:out offset:0 atIndex:0];
      [enc drawPrimitives:vs ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle
        vertexStart:0 vertexCount:3];
      if (stats)
        [enc sampleCountersInBuffer:samples atSampleIndex:1 withBarrier:YES];
      [enc endEncoding];
      if (getenv("DUMP"))
        dumpBatches(getenv("DUMP"));
      [cb commit];
      [cb waitUntilCompleted];
      const uint32_t * v = out.contents;
      if (stats)
      {
        NSData * data = [samples resolveCounterRange:NSMakeRange(0, 2)];
        const MTLCounterResultStatistic * r = data.bytes;
        if (!r)
          printf("no counter data\n");
        else
          printf("vertex=%llu clipIn=%llu clipOut=%llu frag=%llu passed=%llu\n",
              r[1].vertexInvocations - r[0].vertexInvocations,
              r[1].clipperInvocations - r[0].clipperInvocations,
              r[1].clipperPrimitivesOut - r[0].clipperPrimitivesOut,
              r[1].fragmentInvocations - r[0].fragmentInvocations,
              r[1].fragmentsPassed - r[0].fragmentsPassed);
      }
      if (vs)
        printf("status=%ld v=%u,%u,%u %s\n", (long)cb.status, v[0], v[1], v[2],
            v[0] == 100 && v[2] == 102 ? "PASS" : "FAIL");
      else
        printf("status=%ld fragments=%u (want 65536) %s\n", (long)cb.status, v[0],
            v[0] == 65536 ? "PASS" : "FAIL");
      return 0;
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

// REPEAT=n: run the mode n times on one device and queue (one GPU context).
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
    const int n = getenv("REPEAT") ? atoi(getenv("REPEAT")) : 1;
    int rc = 0;
    for (int i = 0; i < n; i++)
    {
      rc |= runOnce(dev, queue, mode);
      // ALSO=mode: a second mode on the same context after each run.
      if (getenv("ALSO"))
        rc |= runOnce(dev, queue, getenv("ALSO"));
    }
    return rc;
  }
}
