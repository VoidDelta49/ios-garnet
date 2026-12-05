#!/usr/bin/env python3
"""Put a file bundle for the in-kernel installer (xnu patch 1021, boot-arg sweetinstall=1) into an ADT.

  adt-addinstall.py IN.adt OUT.adt MANIFEST

MANIFEST: one file per line, in install order (the kernel stops at the first failure, so put a
file that switches things over, like launchd.plist, last); '#' starts a comment:

  SOURCE  DEST  MODE  UID  GID  [backup]

SOURCE is relative to the manifest's directory (or absolute), DEST an absolute path on the iOS
root, MODE octal. `backup`: an existing, different DEST is kept as DEST.pre-topaz first (once).

Node /chosen/sweet-install: "count" = u32 N, "e000".. = header (magic "SWI1", flags, mode, uid,
gid, path_len, data_len, 0; u32 each), the path (NUL-terminated, padded to 4), the data. The rest
of IN.adt is kept byte for byte (an existing sweet-install node is replaced). The output holds
whatever the sources hold: keep it out of git (shim/out/ is ignored).
"""
import hashlib, os, shlex, struct, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import adt  # noqa: E402

NODE = 'sweet-install'
MAGIC = 0x31495753          # "SWI1" little endian
BACKUP = 1
MAX_FILE = 64 << 20


def entries(manifest):
    base = os.path.dirname(os.path.abspath(manifest))
    out = []
    for ln, line in enumerate(open(manifest), 1):
        line = line.split('#', 1)[0].strip()
        if not line:
            continue
        f = shlex.split(line)
        if len(f) not in (5, 6) or (len(f) == 6 and f[5] != 'backup'):
            sys.exit(f'{manifest}:{ln}: want SOURCE DEST MODE UID GID [backup]')
        src = f[0] if os.path.isabs(f[0]) else os.path.join(base, f[0])
        dest, mode, uid, gid = f[1], int(f[2], 8), int(f[3]), int(f[4])
        if not dest.startswith('/') or '/../' in dest + '/' or len(dest.encode()) > 1000:
            sys.exit(f'{manifest}:{ln}: bad destination {dest!r}')
        data = open(src, 'rb').read()
        if len(data) > MAX_FILE:
            sys.exit(f'{manifest}:{ln}: {src} is larger than {MAX_FILE} bytes')
        out.append((src, dest, mode, uid, gid, BACKUP if len(f) == 6 else 0, data))
    if not out or len(out) > 256:
        sys.exit(f'{manifest}: {len(out)} entries (1..256)')
    dests = [e[1] for e in out]
    if len(set(dests)) != len(dests):
        sys.exit(f'{manifest}: a destination repeats')
    return out


def entry_blob(dest, mode, uid, gid, flags, data):
    path = dest.encode() + b'\0'
    path += b'\0' * (-len(path) & 3)
    hdr = struct.pack('<8I', MAGIC, flags, mode, uid, gid, len(dest.encode()) + 1, len(data), 0)
    return hdr + path + data


def main():
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    src_adt, out_adt, manifest = sys.argv[1:]
    es = entries(manifest)
    root, _ = adt.parse(open(src_adt, 'rb').read())
    chosen = next((c for c in root.children if c.name == 'chosen'), None)
    if chosen is None:
        sys.exit('no /chosen in ' + src_adt)
    chosen.children = [c for c in chosen.children if c.name != NODE]
    node = adt.Node()
    node.props = [('name', 0, NODE.encode() + b'\0'), ('count', 0, struct.pack('<I', len(es)))]
    for i, (src, dest, mode, uid, gid, flags, data) in enumerate(es):
        node.props.append((f'e{i:03d}', 0, entry_blob(dest, mode, uid, gid, flags, data)))
        print(f'  e{i:03d} {dest}  {mode:04o} {uid}:{gid}{" backup" if flags else ""}  {len(data)} B  '
              f'sha256 {hashlib.sha256(data).hexdigest()[:16]}', file=sys.stderr)
    chosen.children.append(node)
    blob = adt.serialize(root)
    check, end = adt.parse(blob)
    assert end == len(blob)
    open(out_adt, 'wb').write(blob)
    print(f'{out_adt}: {len(blob)} bytes ({len(es)} entries in /chosen/{NODE})', file=sys.stderr)


if __name__ == '__main__':
    main()
