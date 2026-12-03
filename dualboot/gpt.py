#!/usr/bin/env python3
"""GPT editor for the garnet dual boot. Works on a disk image or on a
"shadow" of the phone's LUN that dualboot/garnet-dualboot.sh builds from the
two GPT copies it pulls with adb (same size as the LUN, sparse, only the GPT
sectors filled in). Never touches anything but GPT headers and entry arrays.

    gpt.py show    DISK [--sector 4096]
    gpt.py carve   DISK --size 64G [--name iosroot] [--from userdata] [--min-left 16G]
    gpt.py remove  DISK [--name iosroot] [--into userdata]
    gpt.py regions DISK          # "first count" of the primary and backup GPT, in sectors
    gpt.py mkimage DISK SIZE     # test helper: blank disk with a garnet-like layout

carve: userdata must be the last partition on its LUN. Its tail (aligned to
1 MiB) becomes a new partition with the HFS+ type GUID; userdata ends where
it starts. f2fs cannot shrink, so Android's data has to be formatted once
afterwards (the script does that with `fastboot -w`).
remove: the exact reverse; userdata grows back over the space. Android's
f2fs keeps working at its old size until the next format or resize.f2fs.
"""
import argparse, binascii, os, struct, sys, uuid

HDR = struct.Struct('<8sIIIIQQQQ16sQIII')  # 92 bytes
ENT = struct.Struct('<16s16sQQQ72s')       # 128 bytes
HFSPLUS = uuid.UUID('48465300-0000-11aa-aa11-00306543ecac')
LINUX_DATA = uuid.UUID('0fc63daf-8483-4772-8e79-3d69d8477de4')
MiB = 1 << 20


def parse_size(s):
    m = {'K': 1 << 10, 'M': 1 << 20, 'G': 1 << 30, 'T': 1 << 40}
    s = s.strip().upper().rstrip('B').rstrip('I')
    return int(float(s[:-1]) * m[s[-1]]) if s and s[-1] in m else int(s)


class Entry:
    def __init__(self, raw, index):
        t, u, self.first, self.last, self.attr, name = ENT.unpack(raw)
        self.type, self.uuid, self.index = uuid.UUID(bytes_le=t), uuid.UUID(bytes_le=u), index
        self.name = name.decode('utf-16-le').split('\0')[0]
        self.extra = raw[ENT.size:]

    @property
    def used(self):
        return self.type.int != 0

    def pack(self, size):
        name = self.name.encode('utf-16-le')[:72].ljust(72, b'\0')
        raw = ENT.pack(self.type.bytes_le, self.uuid.bytes_le, self.first, self.last, self.attr, name)
        return (raw + self.extra).ljust(size, b'\0')[:size]


class GPT:
    def __init__(self, path, ss=4096):
        self.path, self.ss = path, ss
        self.size = os.path.getsize(path) if not path.startswith('/dev/') else self._devsize(path)
        self.nsect = self.size // ss
        with open(path, 'rb') as f:
            self.primary = self._read_header(f, 1)
            self.backup = self._read_header(f, self.primary['alt'])
            self.entries = self._read_entries(f, self.primary)
            backup_entries = self._read_entries(f, self.backup)
        if [e.pack(self.primary['esize']) for e in self.entries] != \
           [e.pack(self.backup['esize']) for e in backup_entries]:
            raise SystemExit('primary and backup GPT entry arrays differ: refusing to edit')
        if self.primary['alt'] != self.nsect - 1:
            raise SystemExit(f'backup GPT at LBA {self.primary["alt"]}, expected {self.nsect - 1}: '
                             'wrong sector size or disk size?')

    @staticmethod
    def _devsize(path):
        with open(path, 'rb') as f:
            return f.seek(0, 2)

    def _read(self, f, lba, n=1):
        f.seek(lba * self.ss)
        return f.read(n * self.ss)

    def _read_header(self, f, lba):
        raw = self._read(f, lba)
        (sig, rev, hsize, crc, _r, my, alt, fu, lu, guid, elba, n, esz, ecrc) = HDR.unpack_from(raw)
        if sig != b'EFI PART':
            raise SystemExit(f'no GPT header at LBA {lba} (sector size {self.ss}?)')
        h = bytearray(raw[:hsize]); h[16:20] = b'\0\0\0\0'
        if binascii.crc32(h) != crc:
            raise SystemExit(f'GPT header at LBA {lba}: bad CRC')
        return dict(raw=raw, rev=rev, hsize=hsize, my=my, alt=alt, first_usable=fu, last_usable=lu,
                    guid=guid, elba=elba, n=n, esize=esz, ecrc=ecrc)

    def _esectors(self, h):
        return (h['n'] * h['esize'] + self.ss - 1) // self.ss

    def _read_entries(self, f, h):
        raw = self._read(f, h['elba'], self._esectors(h))[:h['n'] * h['esize']]
        if binascii.crc32(raw) != h['ecrc']:
            raise SystemExit(f'GPT entries at LBA {h["elba"]}: bad CRC')
        return [Entry(raw[i * h['esize']:(i + 1) * h['esize']], i) for i in range(h['n'])]

    def regions(self):
        p = (0, self.primary['elba'] + self._esectors(self.primary))
        b = (self.backup['elba'], self.nsect - self.backup['elba'])
        return p, b

    def find(self, name):
        hits = [e for e in self.entries if e.used and e.name == name]
        if len(hits) > 1:
            raise SystemExit(f'{len(hits)} partitions named {name}')
        return hits[0] if hits else None

    def used(self):
        return sorted((e for e in self.entries if e.used), key=lambda e: e.first)

    def write(self):
        esz = self.primary['esize']
        arr = b''.join(e.pack(esz) for e in self.entries)
        ecrc = binascii.crc32(arr)
        pad = arr.ljust(self._esectors(self.primary) * self.ss, b'\0')
        with open(self.path, 'r+b') as f:
            for h, my, alt, elba in ((self.primary, 1, self.nsect - 1, self.primary['elba']),
                                     (self.backup, self.nsect - 1, 1, self.backup['elba'])):
                hdr = bytearray(h['raw'][:h['hsize']])
                struct.pack_into('<QQ', hdr, 24, my, alt)
                struct.pack_into('<Q', hdr, 72, elba)
                struct.pack_into('<I', hdr, 88, ecrc)
                struct.pack_into('<I', hdr, 16, 0)
                struct.pack_into('<I', hdr, 16, binascii.crc32(hdr))
                f.seek(elba * self.ss); f.write(pad)
                f.seek(my * self.ss); f.write(bytes(hdr).ljust(self.ss, b'\0'))
            f.flush(); os.fsync(f.fileno())

    def show(self):
        print(f'{self.path}: {self.nsect} sectors of {self.ss} B = {self.size / (1 << 30):.1f} GiB, '
              f'usable {self.primary["first_usable"]}..{self.primary["last_usable"]}')
        for e in self.used():
            gib = (e.last - e.first + 1) * self.ss / (1 << 30)
            print(f'  {e.index:3d} {e.name:<20} {e.first:>10} {e.last:>10} {gib:9.2f} GiB  attr={e.attr:#018x}')


def cmd_carve(g, a):
    if g.find(a.name):
        raise SystemExit(f'{a.name} already exists: nothing to do (remove it first to change the size)')
    ud = g.find(a.src)
    if not ud:
        raise SystemExit(f'no partition named {a.src} on this LUN')
    later = [e for e in g.used() if e.first > ud.first]
    if later:
        raise SystemExit(f'{a.src} is not the last partition (after it: {", ".join(e.name for e in later)})')
    want = parse_size(a.size) // g.ss
    align = MiB // g.ss
    new_first = (ud.last + 1 - want) // align * align
    left = (new_first - ud.first) * g.ss
    if left < parse_size(a.min_left):
        raise SystemExit(f'{a.src} would keep only {left / (1 << 30):.1f} GiB (< {a.min_left}): refusing')
    free = [e for e in g.entries if not e.used]
    if not free:
        raise SystemExit('no free GPT entry')
    new = free[0]
    new.type, new.uuid, new.name, new.attr = HFSPLUS, uuid.uuid4(), a.name, 0
    new.first, new.last = new_first, ud.last
    ud.last = new_first - 1
    g.write()
    print(f'{a.src}: now {(ud.last - ud.first + 1) * g.ss / (1 << 30):.2f} GiB; '
          f'{a.name}: LBA {new.first}..{new.last} = {(new.last - new.first + 1) * g.ss / (1 << 30):.2f} GiB')


def cmd_remove(g, a):
    ios, ud = g.find(a.name), g.find(a.into)
    if not ios:
        raise SystemExit(f'no {a.name} partition: nothing to remove')
    if not ud or ud.last + 1 != ios.first:
        raise SystemExit(f'{a.name} does not directly follow {a.into}: remove it by hand')
    ud.last = ios.last
    ios.type, ios.uuid, ios.name, ios.first, ios.last, ios.attr = uuid.UUID(int=0), uuid.UUID(int=0), '', 0, 0, 0
    g.write()
    print(f'{a.name} removed; {a.into} back to {(ud.last - ud.first + 1) * g.ss / (1 << 30):.2f} GiB')


def mkimage(path, size, ss, boot_lun=False):
    """Blank sparse disk with a garnet-like LUN0 GPT, or (boot_lun) a LUN
    holding boot_a/boot_b with Android's usual slot A state (for tests)."""
    nsect = parse_size(size) // ss
    n, esize = 128, 128
    es = n * esize // ss
    if boot_lun:
        a_attr = (3 << 48) | (1 << 50) | (7 << 51) | (1 << 54)   # active, prio 3, successful
        b_attr = (2 << 48) | (7 << 51) | (1 << 54)               # after an OTA: old but bootable
        parts = [('abl_a', 6, 261, 0), ('abl_b', 262, 517, 0), ('boot_a', 1024, 1024 + 24575, a_attr),
                 ('boot_b', 1024 + 24576, 1024 + 49151, b_attr), ('vendor_boot_a', 51200, 51200 + 24575, 0),
                 ('vendor_boot_b', 75776, 75776 + 24575, 0)]
    else:
        parts = [('ssd', 6, 7, 0), ('persist', 8, 8 + 8191, 0), ('misc', 8 + 8192, 8 + 8192 + 255, 0),
                 ('super', 16384, 16384 + 2359295, 0)]
        parts.append(('userdata', parts[-1][2] + 1, nsect - 1 - es - 1, 0))
    entries = b''
    for name, first, last, attr in parts:
        entries += ENT.pack(LINUX_DATA.bytes_le, uuid.uuid4().bytes_le, first, last, attr,
                            name.encode('utf-16-le').ljust(72, b'\0'))
    entries = entries.ljust(n * esize, b'\0')
    with open(path, 'wb') as f:
        f.truncate(nsect * ss)
        for my, alt, elba in ((1, nsect - 1, 2), (nsect - 1, 1, nsect - 1 - es)):
            hdr = bytearray(HDR.pack(b'EFI PART', 0x10000, 92, 0, 0, my, alt, 2 + es, nsect - 2 - es,
                                     uuid.uuid4().bytes_le, elba, n, esize, binascii.crc32(entries)))
            struct.pack_into('<I', hdr, 16, binascii.crc32(hdr))
            f.seek(elba * ss); f.write(entries)
            f.seek(my * ss); f.write(bytes(hdr))
        # protective MBR
        mbr = bytearray(512)
        mbr[446:462] = struct.pack('<BBBBBBBBII', 0, 0, 2, 0, 0xee, 0xff, 0xff, 0xff, 1, min(nsect - 1, 0xffffffff))
        mbr[510:512] = b'\x55\xaa'
        f.seek(0); f.write(mbr)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('cmd', choices=['show', 'carve', 'remove', 'regions', 'mkimage'])
    ap.add_argument('disk')
    ap.add_argument('mksize', nargs='?')
    ap.add_argument('--sector', type=int, default=4096)
    ap.add_argument('--size', default='64G')
    ap.add_argument('--name', default='iosroot')
    ap.add_argument('--from', dest='src', default='userdata')
    ap.add_argument('--into', default='userdata')
    ap.add_argument('--min-left', default='16G')
    ap.add_argument('--boot-lun', action='store_true', help='mkimage: a boot_a/boot_b LUN')
    a = ap.parse_args()
    if a.cmd == 'mkimage':
        return mkimage(a.disk, a.mksize or '128G', a.sector, a.boot_lun)
    g = GPT(a.disk, a.sector)
    if a.cmd == 'show':
        g.show()
    elif a.cmd == 'regions':
        (pf, pc), (bf, bc) = g.regions()
        print(pf, pc, bf, bc)
    elif a.cmd == 'carve':
        cmd_carve(g, a); GPT(a.disk, a.sector).show()
    elif a.cmd == 'remove':
        cmd_remove(g, a); GPT(a.disk, a.sector).show()


if __name__ == '__main__':
    main()
