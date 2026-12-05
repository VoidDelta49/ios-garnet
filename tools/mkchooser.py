#!/usr/bin/env python3
"""Build the garnet boot-menu image: the shim (+ XNU payload) with Android's own
kernel and ramdisk inside, so one boot.img shows Android / iOS at power-on.

  tools/mkchooser.py SHIM_IMAGE ANDROID_BOOT_IMG OUT_BOOT_IMG

SHIM_IMAGE is shim/out/Image after `shim/build.sh PAYLOAD` (shim + XNU payload,
header image_size = file size). ANDROID_BOOT_IMG is the boot.img Android boots
from (stock, or KernelSU/Magisk-patched), header v3 or v4.

Kernel field layout (see shim/menu.c):
  [shim | XNU payload | pad to 2 MiB | Android Image]
  arm64 header res2 = b"SWMENU01", res3 = Android's offset, res4 = its length,
  image_size = offset + Android's own size (bss) rounded to 4K + 2 MiB slack.
Ramdisk and cmdline are Android's, so ABL prepares initrd + bootconfig as for stock.
Nothing is flashed here.
"""
import gzip
import hashlib
import shutil
import struct
import subprocess
import sys

PAGE = 4096
SZ_2M = 0x200000
ARM64_MAGIC = b"ARM\x64"


def up(n, a):
    return (n + a - 1) // a * a


def parse_boot(data):
    if data[:8] != b"ANDROID!":
        sys.exit("android boot: not a boot image")
    kernel_size, ramdisk_size, os_version, header_size = struct.unpack_from("<4I", data, 8)
    version = struct.unpack_from("<I", data, 40)[0]
    if version not in (3, 4):
        sys.exit(f"android boot: header v{version}, need v3/v4")
    cmdline = data[44:44 + 1536]
    k0 = PAGE
    r0 = k0 + up(kernel_size, PAGE)
    return {
        "version": version,
        "os_version": os_version,
        "cmdline": cmdline,
        "kernel": data[k0:k0 + kernel_size],
        "ramdisk": data[r0:r0 + ramdisk_size],
    }


def raw_kernel(k):
    if k[:2] == b"\x1f\x8b":
        k = gzip.decompress(k)
    elif k[:4] == b"\x02\x21\x4c\x18" or k[:4] == b"\x04\x22\x4d\x18":
        if not shutil.which("lz4"):
            sys.exit("android kernel is lz4-compressed: install lz4")
        k = subprocess.run(["lz4", "-dc"], input=k, capture_output=True, check=True).stdout
    if k[0x38:0x3c] != ARM64_MAGIC:
        sys.exit("android kernel: no arm64 Image header after decompression")
    return k


def main():
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    shim = bytearray(open(sys.argv[1], "rb").read())
    boot = parse_boot(open(sys.argv[2], "rb").read())

    if shim[0x38:0x3c] != ARM64_MAGIC:
        sys.exit("shim image: no arm64 header")
    if shim[0x20:0x28] == b"SWMENU01":
        sys.exit("shim image already has an Android kernel (use shim/out/Image)")
    if struct.unpack_from("<Q", shim, 16)[0] != len(shim):
        sys.exit("shim image: image_size != file size (build it with a payload: shim/build.sh PAYLOAD)")

    android = raw_kernel(boot["kernel"])
    a_text, a_isz = struct.unpack_from("<QQ", android, 8)
    a_flags = struct.unpack_from("<Q", android, 24)[0]
    if a_text != 0 or not (a_flags & 8):
        print(f"note: Android text_offset {a_text:#x} flags {a_flags:#x} (the shim handles it)")

    off = up(len(shim), SZ_2M)
    image = shim + bytes(off - len(shim)) + android
    image_size = off + up(max(len(android), a_isz), PAGE) + SZ_2M
    struct.pack_into("<Q", image, 16, image_size)
    image[0x20:0x28] = b"SWMENU01"
    struct.pack_into("<QQ", image, 0x28, off, len(android))

    ramdisk = boot["ramdisk"]
    hdr = bytearray(PAGE)
    hdr[0:8] = b"ANDROID!"
    struct.pack_into("<4I", hdr, 8, len(image), len(ramdisk), boot["os_version"], 1584)
    struct.pack_into("<I", hdr, 40, 4)
    hdr[44:44 + 1536] = boot["cmdline"]
    struct.pack_into("<I", hdr, 1580, 0)	# boot signature size (v4)

    out = bytearray(hdr)
    out += image + bytes(up(len(image), PAGE) - len(image))
    out += ramdisk + bytes(up(len(ramdisk), PAGE) - len(ramdisk))
    open(sys.argv[3], "wb").write(out)

    print(f"shim+payload {len(shim)} B, Android Image at +{off:#x} ({len(android)} B, "
          f"image_size {a_isz:#x}), kernel field {len(image)} B, image_size {image_size:#x}")
    print(f"ramdisk {len(ramdisk)} B (Android's), cmdline {boot['cmdline'].rstrip(bytes(1))!r}")
    print(f"{sys.argv[3]}: {len(out)} B sha256 {hashlib.sha256(out).hexdigest()[:16]}")


if __name__ == "__main__":
    main()
