# lldb script for ngreen-wspatch.sh: drop two asserts in CoreAnimation's
# CA::OGL::Context::push_surface in the attached WindowServer (Tahoe 25G229).
# FlattenManager shares a flattened layer's surface across render contexts;
# when another context (a capture, a new display) pushes it, it is neither
# tracked by that context nor guaranteed not to be its current target.
# Pushing it anyway is what the found path does. NG_ADDR = push_surface+0x35.
import lldb, os
base = int(os.environ["NG_ADDR"], 0)
sites = [
    (0x00, "0f84e5010000"),  # je  -> assert(_current_surface != surf)
    (0x96, "0f8486010000"),  # je  -> assert(found != slist->end ())
]
p = lldb.debugger.GetSelectedTarget().GetProcess()
for off, expect in sites:
    e = lldb.SBError()
    cur = p.ReadMemory(base + off, 6, e)
    if cur == bytes.fromhex(expect):
        n = p.WriteMemory(base + off, bytes.fromhex("660f1f440000"), e)
        print("ngpatch: patched", hex(base + off), n, e.Success())
    else:
        print("ngpatch: site", hex(base + off), "has", cur.hex() if cur else None)
