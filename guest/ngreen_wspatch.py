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
