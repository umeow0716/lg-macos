# lldb script for ngreen-wspatch.sh: drop two asserts in CoreAnimation's
# CA::OGL::Context::push_surface in the attached WindowServer.
# FlattenManager shares a flattened layer's surface across render contexts;
# when another context (a capture, a new display) pushes it, it is neither
# tracked by that context nor guaranteed not to be its current target.
# Pushing it anyway is what the found path does.
import lldb
sites = [
    # cmp %rsi, 0x2d8(%rdi); je -> assert(_current_surface != surf)
    "4839b7d80200000f84",
    # cmpq $0, (%r12); mov -0x68(%rbp), %r8; mov -0x54(%rbp), %ecx;
    # je -> assert(found != slist->end ())
    "49833c24004c8b45988b4dac0f84",
]
target = lldb.debugger.GetSelectedTarget()
p = target.GetProcess()
module = target.FindModule(lldb.SBFileSpec("QuartzCore"))
text = module.FindSection("__TEXT")
base = text.GetLoadAddress(target)
e = lldb.SBError()
code = p.ReadMemory(base, text.GetByteSize(), e)
for site in sites:
    pattern = bytes.fromhex(site)
    at = code.find(pattern) if code else -1
    if at < 0 or code.find(pattern, at + 1) >= 0:
        print("ngpatch: no unique match for", site)
        continue
    je = base + at + len(pattern) - 2
    n = p.WriteMemory(je, bytes.fromhex("660f1f440000"), e)
    print("ngpatch: patched", hex(je), n, e.Success())

# CoreDisplay gives a display IOSurface-backed (GPU-composited) surfaces only
# with IOPresentment, which it enables when every IOFramebuffer's class names
# a known GPU vendor. Here the only framebuffers are IONDRVFramebuffer (boot
# and virtio), so the vendor set is empty, IOPresentment stays off and
# WindowServer composites every display, the capture target included, in
# software (6 cores for ~1 frame/s). Report the Intel iGPU and turn it on;
# CoreDisplay checks on each surface request, so live displays switch over.
cd = target.FindModule(lldb.SBFileSpec("CoreDisplay"))
def cdsym(name):
    syms = cd.FindSymbols(name)
    return syms.GetContextAtIndex(0).GetSymbol().GetStartAddress().GetLoadAddress(target) if syms.GetSize() == 1 else 0
vendors = cdsym("_ZZ19GetSystemGPUVendorsE10gpuVendors")
pred = cdsym("_ZZ19GetSystemGPUVendorsE4pred")
useiop = cdsym("_ZN11CoreDisplayL6useIOPE")
if vendors and pred and useiop:
    if p.ReadUnsignedFromMemory(vendors, 4, e) == 0:
        p.WriteMemory(vendors, (2).to_bytes(4, "little"), e)   # kGPUVendorIntel
        p.WriteMemory(pred, (2**64 - 1).to_bytes(8, "little"), e)  # dispatch_once done
        p.WriteMemory(useiop, b"\x01", e)
        print("ngpatch: IOPresentment on", e.Success())
else:
    print("ngpatch: CoreDisplay IOPresentment symbols not found")

# A display without a valid VBL period (the firmware framebuffer has no vblank
# and reports 0 Hz modes) is paced at CoreDisplay's 33,333,333 ns fallback:
# 30 Hz for the display link, so for every animation. Fall back to 144 Hz,
# the Looking Glass target rate.
vbl = cdsym("_ZL14MPGetVBLTimingPK16CGXDisplayDevicePyS2_")
fallback = vbl + 0xa5 if vbl else 0
if fallback and p.ReadMemory(fallback, 1, e) == b"\xb9":
    p.WriteMemory(fallback + 1, (1000000000 // 144).to_bytes(4, "little"), e)
    print("ngpatch: VBL fallback 144 Hz", e.Success())
else:
    print("ngpatch: VBL fallback not patched", hex(fallback))

# With no vblank source the prior VBL is simply "now" when WindowServer asks,
# i.e. its own 60 Hz update cadence, off the 144 Hz period grid; CVDisplayLink
# then snaps to 120 Hz. Round it down onto the period grid instead.
grid = vbl + 0xcd if vbl else 0
if grid and p.ReadMemory(grid, 3, e) == bytes.fromhex("4889c1") and p.ReadMemory(vbl + 0xea, 1, e) == b"\x48":
    # mov r8,rax; mov rcx,[r14]; xor edx,edx; div rcx; sub r8,rdx; mov [rbx],r8; jmp +0xea
    p.WriteMemory(grid, bytes.fromhex("4989c0498b0e31d248f7f14929d04c8903eb0a"), e)
    print("ngpatch: VBL grid", e.Success())
else:
    print("ngpatch: VBL grid not patched", hex(grid))
