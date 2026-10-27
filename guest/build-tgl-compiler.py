#!/usr/bin/env python3
"""Give the TGL MTLDriver a Gen12-capable Metal shader compiler.

Tahoe's libMTLIGCCompilerPlugin speaks the current AIR plugin interface but its
libigc stops at Gen11. The donor (16.0.32) libigc exports the same
CreateShaderCompilerAIR/Compile*AIRFn entry points and supports TGL, so the
Tahoe plugin is kept and the backend swapped. MTLCompiler only accepts plugins
from registered /System paths, so this patches the system volume:

  install-tgl-compiler.py <mounted system volume root>

followed by `bless --create-snapshot` (see install-tgl-compiler.sh).
"""
import os
import shutil
import subprocess
import sys

SHARED = '/System/Library/Extensions/AppleIntelGraphicsShared.bundle/Contents'
DONOR = '/Library/Extensions/AppleIntelGraphicsShared.bundle/Contents'
TGL_ICB = ('/Library/Extensions/AppleIntelTGLGraphicsMTLDriver.bundle'
           '/Contents/Resources/runtime.gpuencode.split')
BACKUP = '/Users/Shared/ngreen-system-backup/AppleIntelGraphicsShared'


def same_length(old, new):
    """Pad `new` with '/' so it matches the length of `old`."""
    pad = len(old) - len(new)
    assert pad >= 0, (old, new)
    head, tail = new[1:].split('/', 1)
    return ('/' + head + '/' * (pad + 1) + tail).encode()


def replace(data, old, new):
    old = old.encode() if isinstance(old, str) else old
    assert data.count(old) == 1, old
    return data.replace(old, new)


def patch_plugin(data):
    # getICBFile: platforms 0x1c/0x1d (ICL) -> 0x21/0x22 (TGL), using the TGL
    # driver's gpuencode runtime copied next to the compiler.
    icl = ('/System/Library/Extensions/AppleIntelICLGraphicsMTLDriver.bundle'
           '/Contents/Resources/runtime.gpuencode.split')
    data = replace(data, icl, same_length(icl, SHARED + '/Resources/runtime.gpuencode.split'))
    # 8d 48 e4 = lea ecx,[rax-0x1c]; 83 f9 02 = cmp ecx,2
    return replace(data, bytes.fromhex('8d48e483f902'), bytes.fromhex('8d48df83f902'))


def main(root):
    dst = root + SHARED
    if not os.path.exists(BACKUP):
        shutil.copytree(SHARED, BACKUP)

    shutil.copy2(DONOR + '/MacOS/libigc.dylib', dst + '/MacOS/libigc.dylib')
    shutil.copy2(DONOR + '/Resources/runtime.igc64.split',
                 dst + '/Resources/runtime.igc64.split')
    shutil.copy2(TGL_ICB, dst + '/Resources/runtime.gpuencode.split')

    plugin = dst + '/MacOS/libMTLIGCCompilerPlugin.dylib'
    with open(BACKUP + '/MacOS/libMTLIGCCompilerPlugin.dylib', 'rb') as f:
        data = patch_plugin(f.read())
    with open(plugin, 'wb') as f:
        f.write(data)
    subprocess.run(['codesign', '-f', '-s', '-', plugin], check=True)
    print('patched', dst)


if __name__ == '__main__':
    sys.exit(main(sys.argv[1]))
