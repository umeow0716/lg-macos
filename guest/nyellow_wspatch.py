# lldb script for nyellow-wspatch.sh: drop two asserts in CoreAnimation's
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
        print("nypatch: no unique match for", site)
        continue
    je = base + at + len(pattern) - 2
    n = p.WriteMemory(je, bytes.fromhex("660f1f440000"), e)
    print("nypatch: patched", hex(je), n, e.Success())

# CoreDisplay gives a display IOSurface-backed (GPU-composited) surfaces only
# with IOPresentment, which it enables when every IOFramebuffer's class names
# a known GPU vendor and IOPresentment has a display pipe for it. Here the only
# framebuffers are IONDRVFramebuffer (boot and virtio): without help the vendor
# set is empty, IOPresentment stays off and WindowServer composites every
# display, the capture target included, in software (6 cores for ~1 frame/s).
# NootedYellow's ICL path names the vendor and adds a kernel display pipe for
# the virtio display (kern_iop.cpp); without that pipe report the Intel iGPU
# and turn IOPresentment on here. CoreDisplay checks on each surface request,
# so live displays switch over.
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
    import os, subprocess
    # debug.ngiop: 1 pipe | 2 AGDC. CoreDisplay may not have looked for pipes
    # yet when this runs right after WindowServer starts: ask the kernel.
    kpipe = subprocess.run(["/usr/sbin/sysctl", "-n", "debug.ngiop"], capture_output=True, text=True).stdout.strip()
    if kpipe == "3":
        print("nypatch: IOPresentment display pipe from the kernel")
    elif os.path.exists("/etc/nyellow-noiop"):
        print("nypatch: IOPresentment left off (/etc/nyellow-noiop)")
    else:
        # No pipe: CoreDisplay's display pipes check clears useIOP (again
        # during session start, see nyellow-wspatch.sh): set it.
        p.WriteMemory(useiop, b"\x01", e)
        print("nypatch: IOPresentment on", e.Success())
else:
    print("nypatch: CoreDisplay IOPresentment symbols not found")
