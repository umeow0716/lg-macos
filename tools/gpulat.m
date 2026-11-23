#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include <time.h>
// GPU round-trip latency: commit a tiny render pass and wait for completion.
// Prints commit->completed percentiles and, when the driver reports them,
// GPU execution time and the delay between GPU end and the CPU seeing it.
static double now() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }
static int cmp(const void *a, const void *b) { double x = *(double *)a, y = *(double *)b; return x < y ? -1 : x > y; }
static void report(const char *n, double *v, int c) {
  qsort(v, c, sizeof(double), cmp);
  printf("%-22s p50 %7.3f p90 %7.3f p99 %7.3f max %7.3f ms\n", n, v[c / 2], v[c * 9 / 10], v[c * 99 / 100], v[c - 1]);
}
int main(int argc, char **argv) { @autoreleasepool {
  int iters = argc > 1 ? atoi(argv[1]) : 500;
  double gapms = argc > 2 ? atof(argv[2]) : 2;
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
  id<MTLCommandQueue> q = [dev newCommandQueue];
  MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:256 height:256 mipmapped:NO];
  td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate;
  id<MTLTexture> t = [dev newTextureWithDescriptor:td];
  double *cm = calloc(iters, sizeof(double)), *rt = calloc(iters, sizeof(double)), *gpu = calloc(iters, sizeof(double)), *notify = calloc(iters, sizeof(double));
  int ng = 0;
  for (int i = 0; i < iters; i++) {
    id<MTLCommandBuffer> cb = [q commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = t; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
    double t0 = now();
    [cb commit];
    cm[i] = now() - t0;
    [cb waitUntilCompleted];
    double t1 = now();
    rt[i] = t1 - t0;
    if (cb.GPUEndTime > 0) {
      gpu[ng] = (cb.GPUEndTime - cb.GPUStartTime) * 1e3;
      notify[ng++] = t1 - cb.GPUEndTime * 1e3; // CFTimeInterval in uptime seconds
    }
    usleep(gapms * 1000);
  }
  report("commit call", cm, iters);
  report("commit->completed", rt, iters);
  if (ng > 10) { report("GPU execution", gpu, ng); report("GPU end->CPU wake", notify, ng); }
  return 0; } }
