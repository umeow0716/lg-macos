#!/usr/bin/env python3
"""Decode the 3DPRIMITIVE windows dumped by `DUMP=file metal-rcs ...`.

  decode-batch.py <gen120.xml> <dump> [instruction-name-substring ...]

Each window is decoded from the alignment that parses cleanly up to its
3DPRIMITIVE. Instructions whose name contains one of the given substrings are
printed with all fields; the rest are listed by name only.
"""
import struct
import sys
import xml.etree.ElementTree as ET


def bits(dwords, dw, lo, hi):
    v = dwords[dw] if dw < len(dwords) else 0
    return (v >> lo) & ((1 << (hi - lo + 1)) - 1)


class Inst:
    def __init__(self, el):
        self.name = el.get('name')
        self.bias = int(el.get('bias', 2))
        self.length = int(el.get('length', 0) or 0)
        self.match = []  # (lo, hi, value) in dword 0
        self.fields = []
        self.len_bits = (0, 7)
        for f in el.iter('field'):
            dw = int(f.get('dword', 0))
            b = f.get('bits')
            if ':' in b:
                hi, lo = map(int, b.split(':'))
            else:
                hi = lo = int(b)
            name = f.get('name')
            if dw == 0 and name == 'DWord Length':
                self.len_bits = (lo, hi)
            elif dw == 0 and f.get('default') is not None:
                self.match.append((lo, hi, int(f.get('default'), 0)))
            self.fields.append((name, dw, lo, hi))

    def matches(self, d0):
        return self.match and all(((d0 >> lo) & ((1 << (hi - lo + 1)) - 1)) == v
                                  for lo, hi, v in self.match)

    def size(self, d0):
        lo, hi = self.len_bits
        if self.name == 'MI_NOOP' or self.length == 1:
            return 1
        return ((d0 >> lo) & ((1 << (hi - lo + 1)) - 1)) + self.bias


def elements(path):
    """Instructions of a genxml file, following its <import> chain."""
    import os
    root = ET.parse(path).getroot()
    own = {el.get('name'): el for el in root.findall('instruction')}
    out = {}
    for imp in root.findall('import'):
        excluded = {e.get('name') for e in imp.findall('exclude')}
        base = elements(os.path.join(os.path.dirname(path), imp.get('name')))
        out.update({k: v for k, v in base.items() if k not in excluded})
    out.update(own)
    return out


def load(path):
    insts = [Inst(el) for el in elements(path).values()]
    # most specific match first
    insts.sort(key=lambda i: -sum(hi - lo + 1 for lo, hi, _ in i.match))
    return insts


def decode(insts, d0):
    for inst in insts:
        if inst.matches(d0):
            return inst
    return None


def walk(insts, words, start, stop):
    out, i = [], start
    while i <= stop:
        inst = decode(insts, words[i])
        if not inst:
            return None
        n = inst.size(words[i])
        out.append((i, inst, words[i:i + n]))
        i += n
    return out if out and out[-1][0] == stop else None


def main():
    insts = load(sys.argv[1])
    show = sys.argv[3:]
    data = open(sys.argv[2], 'rb').read()
    off = 0
    while off < len(data):
        addr, count, prim = struct.unpack_from('<3Q', data, off)
        off += 24
        words = list(struct.unpack_from('<%dI' % count, data, off))
        off += 4 * count
        best = None
        for start in range(0, prim):
            seq = walk(insts, words, start, prim)
            if seq and len(seq) > 8:
                best = seq
                break
        if not best:
            continue
        print('=== window 0x%x: %d instructions before 3DPRIMITIVE' % (addr, len(best)))
        for i, inst, dws in best:
            if any(s in inst.name for s in show):
                print('  %4d %s' % (i, inst.name))
                for name, dw, lo, hi in inst.fields:
                    if dw == 0 or 'Length' in name:
                        continue
                    v = bits(dws, dw, lo, hi)
                    if v:
                        print('         %-40s %#x' % (name, v))
            else:
                print('  %4d %s' % (i, inst.name))


if __name__ == '__main__':
    main()
