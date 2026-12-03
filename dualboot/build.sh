#!/bin/bash
# Build slotswitch: out/slotswitch (static aarch64, no libc, runs on Android)
# and out/slotswitch-host (for dualboot/test.sh). Needs clang + ld.lld.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p out
clang --target=aarch64-linux-gnu -DFREESTANDING -O2 -ffreestanding -fno-builtin -nostdlib -static \
	-fno-stack-protector -fno-pic -fuse-ld=lld -Wl,--build-id=none -e _start -Wall -Wextra \
	slotswitch.c -o out/slotswitch
llvm-strip out/slotswitch
cc -O2 -Wall -Wextra slotswitch.c -o out/slotswitch-host
ls -l out/slotswitch out/slotswitch-host
# Magisk / KernelSU module zip
rm -rf out/module && cp -r module out/module
cp out/slotswitch reboot-ios.sh out/module/
mkdir -p out/module/META-INF/com/google/android
cat > out/module/META-INF/com/google/android/update-binary <<'SH'
#!/sbin/sh
# Standard Magisk module installer (used when flashed from recovery; the
# Magisk/KernelSU apps install modules without it)
umask 022
OUTFD=$2
ZIPFILE=$3
ui_print() { echo "$1"; }
mount /data 2>/dev/null
[ -f /data/adb/magisk/util_functions.sh ] || { ui_print "! Magisk 20.4+ required"; exit 1; }
. /data/adb/magisk/util_functions.sh
install_module
exit 0
SH
echo '#MAGISK' > out/module/META-INF/com/google/android/updater-script
(cd out/module && rm -f ../garnet-dualboot-module.zip && zip -qr ../garnet-dualboot-module.zip .)
ls -l out/garnet-dualboot-module.zip
