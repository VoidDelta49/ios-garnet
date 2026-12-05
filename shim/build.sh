#!/bin/bash
# Build the shim and wrap it in a boot.img v4: the topaz (Xiaomi) ABL ignores
# v1/v2 images. The DTB and the vendor ramdisk come from vendor_boot of the
# active slot; loader.c finds our payload behind the vendor ramdisk.
#
# BOARD=garnet (default) or kunzite picks boards/$BOARD.json -> board.h.
# Without aarch64-linux-gnu-gcc the build uses clang + ld.lld + llvm tools.
set -euo pipefail
cd "$(dirname "$0")"
BOARD=${BOARD:-garnet}
mkdir -p out
python3 ../tools/mkboardh.py ../boards/$BOARD.json board.h
CFLAGS="-O2 -ffreestanding -nostdlib -fno-pic -mgeneral-regs-only -mstrict-align -fno-stack-protector -Wall -Wextra"
# HOLD=1: diagnostics shim keeps its screen until a short key press, then a clean PSCI reset
[ "${HOLD:-0}" = 1 ] && CFLAGS="$CFLAGS -DSHIM_HOLD"
if command -v aarch64-linux-gnu-gcc >/dev/null; then
	CC=aarch64-linux-gnu-gcc; OBJCOPY=aarch64-linux-gnu-objcopy
	READELF=aarch64-linux-gnu-readelf; NM=aarch64-linux-gnu-nm
	LDEXTRA="-Wl,--no-warn-rwx-segments"
else
	CC="clang --target=aarch64-linux-gnu -fuse-ld=lld"; OBJCOPY=llvm-objcopy
	READELF=llvm-readelf; NM=llvm-nm; LDEXTRA=""
	CFLAGS="$CFLAGS -fno-jump-tables -Wno-unused-command-line-argument"
fi
for f in start.S shim.c console.c mmu.c fdt.c loader.c ufs.c keys.c menu.c menuui.c; do
	$CC $CFLAGS -c $f -o out/${f%.*}.o
done
# The image runs wherever ABL puts it with no relocation pass: only the
# header's image_size (start.o, linked at 0) may be an absolute address.
abs=$($READELF -r out/shim.o out/console.o out/mmu.o out/fdt.o out/loader.o out/ufs.o out/keys.o out/menu.o out/menuui.o | grep -c ABS64 || true)
[ "$abs" = 0 ] || { echo "error: $abs absolute relocations in C objects" >&2; exit 1; }
$CC $CFLAGS -static -T shim.ld -Wl,--build-id=none $LDEXTRA -Wl,-N \
	out/start.o out/shim.o out/console.o out/mmu.o out/fdt.o out/loader.o out/ufs.o out/keys.o out/menu.o out/menuui.o -o out/shim.elf
$OBJCOPY -O binary out/shim.elf out/Image
# ABL copies the file; pad to image_size so .bss/stacks exist as zeroed bytes.
size=$((16#$($NM out/shim.elf | awk '$3=="_end"{print $1}')))
truncate -s "$size" out/Image
# Ramdisk: an xnu payload (tools/mkpayload.py) if given as $1, else an empty
# newc cpio (ABL dislikes a zero-size ramdisk on some builds) -> diagnostics.
if [ -n "${1:-}" ]; then
	# topaz ABL drops the v4 boot ramdisk: append the payload to the Image at
	# the first 4K boundary after _end (loader.c) and grow image_size.
	truncate -s $(( (size + 0xfff) & ~0xfff )) out/Image
	cat "$1" >> out/Image
	python3 -c 'import os,struct,sys; f=open(sys.argv[1],"r+b"); f.seek(16); f.write(struct.pack("<Q", os.path.getsize(sys.argv[1])))' out/Image
	(cd out && rm -rf rd && mkdir rd && cd rd && find . | cpio -o -H newc --quiet | gzip -9 > ../ramdisk.bin)
else
	(cd out && rm -rf rd && mkdir rd && cd rd && find . | cpio -o -H newc --quiet | gzip -9 > ../ramdisk.bin)
fi
${MKBOOTIMG:-mkbootimg} --header_version 4 --kernel out/Image --ramdisk out/ramdisk.bin \
	--os_version 13.0.0 --os_patch_level 2025-01 \
	--cmdline "console=null garnet_ios_shim=1" -o out/shim-boot.img
# Host render of the console layout.
gcc -O1 -Wall -o out/host_test console.c host_test.c && ./out/host_test
gcc -O2 -Wall -o out/host_menu console.c menuui.c host_menu.c && ./out/host_menu
ls -l out/Image out/shim-boot.img
