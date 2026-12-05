#!/usr/bin/env python3
"""Carry files in an ADT: node /chosen/sweet-files, one property per file (kernel patch 1018).

  adt-addfiles.py IN.adt OUT.adt FILE [FILE ...]

Each property is named after the file's last path component (at most 31 characters, the ADT
property name limit) and holds its bytes. The kernel's topaz_fw_read() looks there before the
root filesystem, so e.g. the GPU firmware needs no copy on iosroot:

  tools/adt-addfiles.py shim/out/garnet-ios.adt shim/out/garnet-ios-gpufw.adt \\
      research/garnet-vendor/fw/{a710_zap.mdt,a710_zap.b01,gmu_gen70000.bin,a710_sqe.fw}

The rest of IN.adt is kept byte for byte (an existing sweet-files node is replaced).
Firmware is vendor data: keep the output out of git (shim/out/ is ignored).
"""
import os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import adt  # noqa: E402

NODE = 'sweet-files'


def main():
    if len(sys.argv) < 4:
        sys.exit(__doc__)
    src, out, files = sys.argv[1], sys.argv[2], sys.argv[3:]
    root, _ = adt.parse(open(src, 'rb').read())
    chosen = next((c for c in root.children if c.name == 'chosen'), None)
    if chosen is None:
        sys.exit('no /chosen in ' + src)
    chosen.children = [c for c in chosen.children if c.name != NODE]
    node = adt.Node()
    node.props = [('name', 0, NODE.encode() + b'\0')]
    seen = set()
    for f in files:
        name = os.path.basename(f)
        if len(name.encode()) > 31 or name in seen or name == 'name':
            sys.exit(f'{f}: property name {name!r} too long, repeated or reserved')
        seen.add(name)
        data = open(f, 'rb').read()
        if not data:
            sys.exit(f'{f}: empty')
        node.props.append((name, 0, data))
        print(f'  {name}: {len(data)} bytes', file=sys.stderr)
    chosen.children.append(node)
    blob = adt.serialize(root)
    check, end = adt.parse(blob)
    assert end == len(blob)
    open(out, 'wb').write(blob)
    print(f'{out}: {len(blob)} bytes ({len(files)} files in /chosen/{NODE})', file=sys.stderr)


if __name__ == '__main__':
    main()
