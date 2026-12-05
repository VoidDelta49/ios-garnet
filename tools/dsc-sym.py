#!/usr/bin/env python3
"""Symbolize iOS user addresses against a split dyld shared cache (iOS 16, arm64).

  tools/dsc-sym.py CACHE_DIR [--slide HEX] LOG_OR_ADDR...

CACHE_DIR  .../System/Library/Caches/com.apple.dyld of the booted root image
LOG        a sweet log: "SMP <proc> tN pc .. lr .. sp .. bt .." and "CRASH <proc> bt .." lines
ADDR       hex addresses (0x...)

The shared cache slide is per boot. Without --slide it is derived from the sampler's most
common pc, which is a thread parked in a libsystem_kernel trap (mach_msg2_trap & co.).
Uses the cache's own symbol tables: exported (each image's LC_SYMTAB in the shared
__LINKEDIT) and local (the .symbols file). Nothing is written.
"""
import collections
import glob
import os
import re
import struct
import sys

LC_SEGMENT_64, LC_SYMTAB = 0x19, 0x2


class Cache:
    def __init__(self, d):
        self.dir = d
        main = os.path.join(d, "dyld_shared_cache_arm64")
        self.files = {}
        self.maps = []  # (addr, size, file, fileoff)
        for p in [main] + sorted(glob.glob(main + ".*")):
            if p.endswith(".symbols"):
                continue
            f = open(p, "rb")
            h = f.read(0x200)
            if not h.startswith(b"dyld_v1"):
                continue
            mo, mc = struct.unpack_from("<II", h, 0x10)
            f.seek(mo)
            for i in range(mc):
                a, s, fo, _, _ = struct.unpack("<QQQII", f.read(32))
                self.maps.append((a, s, f, fo))
            self.files[p] = f
        self.maps.sort(key=lambda m: m[0])
        h = open(main, "rb").read(0x200)
        self.base = struct.unpack_from("<Q", h, 0xE0)[0]
        io, ic = struct.unpack_from("<II", h, 0x1C0)
        f = self.files[main]
        f.seek(io)
        raw = f.read(32 * ic)
        self.images = []
        for i in range(ic):
            addr, _, _, po, _ = struct.unpack_from("<QQQII", raw, 32 * i)
            f.seek(po)
            path = f.read(512).split(b"\0")[0].decode()
            self.images.append([addr, path, None, None])  # addr, path, segs, syms
        self.images.sort(key=lambda x: x[0])
        self.starts = [x[0] for x in self.images]
        self.local = None

    def read(self, addr, n):
        for a, s, f, fo in self.maps:
            if a <= addr < a + s:
                f.seek(fo + addr - a)
                return f.read(min(n, a + s - addr))
        return None

    def segs(self, img):
        if img[2] is None:
            hdr = self.read(img[0], 32)
            ncmds, size = struct.unpack_from("<II", hdr, 16)
            lc = self.read(img[0] + 32, size)
            segs, symtab, off = [], None, 0
            for _ in range(ncmds):
                cmd, cs = struct.unpack_from("<II", lc, off)
                if cmd == LC_SEGMENT_64:
                    name = lc[off + 8:off + 24].split(b"\0")[0].decode()
                    va, vs, fo, fs = struct.unpack_from("<QQQQ", lc, off + 24)
                    segs.append((name, va, vs, fo))
                elif cmd == LC_SYMTAB:
                    symtab = struct.unpack_from("<IIII", lc, off + 8)
                off += cs
            img[2] = (segs, symtab)
        return img[2]

    def image_for(self, addr):
        import bisect
        i = bisect.bisect_right(self.starts, addr) - 1
        for j in range(max(i - 1, 0), min(i + 2, len(self.images))):
            img = self.images[j]
            for name, va, vs, _ in self.segs(img)[0]:
                if name == "__TEXT" and va <= addr < va + vs:
                    return img
        return None

    def load_local(self):
        if self.local is not None:
            return
        self.local = {}
        p = os.path.join(self.dir, "dyld_shared_cache_arm64.symbols")
        if not os.path.exists(p):
            return
        f = open(p, "rb")
        h = f.read(0x200)
        lo = struct.unpack_from("<Q", h, 0x48)[0]
        f.seek(lo)
        no, nc, so, ss, eo, ec = struct.unpack("<IIIIII", f.read(24))
        f.seek(lo + eo)
        ents = f.read(16 * ec)
        self.lfile, self.lno, self.lso, self.lss = f, lo + no, lo + so, ss
        for i in range(ec):
            dyoff, start, count = struct.unpack_from("<QII", ents, 16 * i)
            self.local[self.base + dyoff] = (start, count)

    def syms(self, img):
        if img[3] is not None:
            return img[3]
        out = []
        segs, symtab = self.segs(img)
        le = [s for s in segs if s[0] == "__LINKEDIT"]
        if symtab and le:
            so, sn, stro, strs = symtab
            _, lva, _, lfo = le[0]
            nl = self.read(lva + so - lfo, 16 * sn) or b""
            st = self.read(lva + stro - lfo, strs) or b""
            for i in range(len(nl) // 16):
                strx, typ, sect, desc, val = struct.unpack_from("<IBBHQ", nl, 16 * i)
                if sect and val and not (typ & 0xE0):
                    out.append((val, st[strx:st.find(b"\0", strx)].decode(errors="replace")))
        self.load_local()
        if img[0] in self.local:
            start, count = self.local[img[0]]
            f = self.lfile
            f.seek(self.lno + 16 * start)
            nl = f.read(16 * count)
            f.seek(self.lso)
            st = f.read(self.lss) if not hasattr(self, "lst") else None
            if st is not None:
                self.lst = st
            st = self.lst
            for i in range(count):
                strx, typ, sect, desc, val = struct.unpack_from("<IBBHQ", nl, 16 * i)
                if sect and val and not (typ & 0xE0):
                    out.append((val, st[strx:st.find(b"\0", strx)].decode(errors="replace")))
        out.sort()
        img[3] = out
        return out

    def sym(self, addr):
        img = self.image_for(addr)
        if not img:
            return None
        import bisect
        s = self.syms(img)
        i = bisect.bisect_right(s, (addr, "\xff")) - 1
        lib = os.path.basename(img[1])
        if i < 0:
            return f"{lib} +{addr - img[0]:#x}"
        return f"{lib} {s[i][1]} +{addr - s[i][0]:#x}"


def derive_slide(c, pcs):
    pc = collections.Counter(pcs).most_common(1)[0][0]
    img = [i for i in c.images if i[1].endswith("/libsystem_kernel.dylib")][0]
    for val, name in c.syms(img):
        if "trap" not in name:
            continue
        slide = (pc - val) & ~0x3FFF
        if 0 <= pc - slide - val < 0x20 and slide < 0x40000000:
            return slide, pc, name
    return None, pc, None


def main():
    args = sys.argv[1:]
    if not args:
        sys.exit(__doc__)
    c = Cache(args.pop(0))
    slide = None
    if args[:1] == ["--slide"]:
        slide = int(args[1], 16)
        args = args[2:]
    lines = []
    for a in args:
        if a.startswith("0x"):
            lines.append(("addr", [int(a, 16)]))
        else:
            for ln in open(a, "rb").read().decode(errors="replace").splitlines():
                if ln.startswith("SMP ") or (ln.startswith("CRASH ") and " bt " in ln):
                    lines.append((ln, [int(x, 16) for x in re.findall(r"0x[0-9a-f]+", ln)]))
    if slide is None:
        pcs = [v[0] for ln, v in lines if ln.startswith("SMP ") and " pc " in ln and v]
        slide, pc, name = derive_slide(c, pcs) if pcs else (None, None, None)
        if slide is None:
            sys.exit("could not derive the slide: pass --slide")
        print(f"# slide {slide:#x} (most common pc {pc:#x} = {name})")
    for ln, vals in lines:
        if ln != "addr":
            print(ln[:100])
        for v in vals:
            if v < 0x180000000 + slide:
                continue
            s = c.sym(v - slide)
            if s:
                print(f"    {v:#x}  {s}")


if __name__ == "__main__":
    main()
