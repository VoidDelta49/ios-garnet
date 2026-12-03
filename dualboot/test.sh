#!/bin/bash
# Offline tests for the dual-boot tools, on sparse disk images (no phone):
#  1. gpt.py carve/remove round trip on a 4K-sector LUN0 the size of a 256 GB garnet
#  2. slotswitch ios-once -> ABL model boots B once, then falls back to A
#  3. slotswitch refuses a disk whose GPT copies differ
set -euo pipefail
SELF=$(realpath "$0")
cd "$(dirname "$0")"
./build.sh >/dev/null
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
n=0; ok() { n=$((n + 1)); echo "PASS: $*"; }

python3 gpt.py mkimage "$T/lun0.img" 238G >/dev/null
before=$(python3 gpt.py show "$T/lun0.img" | tail -n +2)
python3 gpt.py carve "$T/lun0.img" --size 64G >/dev/null
python3 gpt.py show "$T/lun0.img" | grep -q 'iosroot .* 64.00 GiB' && ok "carve makes a 64 GiB iosroot"
fdisk -b 4096 -l "$T/lun0.img" | grep -q 'Apple HFS' && ok "fdisk reads the carved GPT"
! python3 gpt.py carve "$T/lun0.img" --size 64G 2>/dev/null && ok "second carve refused"
python3 gpt.py remove "$T/lun0.img" >/dev/null
[ "$before" = "$(python3 gpt.py show "$T/lun0.img" | tail -n +2)" ] && ok "remove restores the original layout"
python3 gpt.py mkimage "$T/small.img" 64G >/dev/null
! python3 gpt.py carve "$T/small.img" --size 64G 2>/dev/null && ok "carve refused when Android would keep < 16 GiB"

python3 gpt.py mkimage "$T/lun4.img" 1G --boot-lun >/dev/null
S=out/slotswitch-host
$S "$T/lun4.img" ios-once >/dev/null
[ "$(python3 abl_model.py "$T/lun4.img")" = b ] && ok "boot 1 after ios-once: slot B (iOS)"
[ "$(python3 abl_model.py "$T/lun4.img")" = a ] && ok "boot 2: back to slot A (Android)"
[ "$(python3 abl_model.py "$T/lun4.img")" = a ] && ok "boot 3: stays on Android"
$S "$T/lun4.img" ios-once 3 >/dev/null
r=$(for i in 1 2 3 4 5; do python3 abl_model.py "$T/lun4.img"; done | tr -d '\n')
[ "$r" = bbbaa ] && ok "ios-once 3: three iOS boots, then Android ($r)"
$S "$T/lun4.img" ios-once >/dev/null; $S "$T/lun4.img" android >/dev/null
[ "$(python3 abl_model.py "$T/lun4.img")" = a ] && ok "android cancels a pending ios-once"
fdisk -b 4096 -l "$T/lun4.img" >/dev/null 2>&1 && ok "fdisk still reads the boot LUN"

# Android on slot B (after an OTA): iOS must go to A and come back to B
python3 gpt.py mkimage "$T/ota.img" 1G --boot-lun >/dev/null
python3 - "$T/ota.img" <<'PY'
import sys; sys.path.insert(0, '.'); import gpt
g = gpt.GPT(sys.argv[1]); a, b = g.find('boot_a'), g.find('boot_b')
a.attr, b.attr = b.attr, a.attr; g.write()
PY
o=$($S "$T/ota.img" ios-once); [[ $o == *"iOS slot: a"* ]] && ok "Android on B: ios-once targets slot A"
r=$(for i in 1 2 3; do python3 abl_model.py "$T/ota.img"; done | tr -d '\n')
[ "$r" = abb ] && ok "Android on B: one iOS boot, then back to B ($r)"

cp --sparse=always "$T/lun4.img" "$T/bad.img"
python3 - "$T/bad.img" <<'PY'
import sys, struct
f = open(sys.argv[1], 'r+b'); f.seek(2 * 4096 + 2 * 128 + 48); f.write(struct.pack('<Q', 1 << 50))
PY
h0=$(sha256sum < "$T/bad.img")
! $S "$T/bad.img" ios-once 2>/dev/null && ok "corrupt GPT copy: slotswitch refuses"
[ "$h0" = "$(sha256sum < "$T/bad.img")" ] && ok "...and wrote nothing"
file out/slotswitch | grep -q 'ARM aarch64.*statically linked' && ok "phone binary is static aarch64 ($(stat -c %s out/slotswitch) bytes)"
want=$(grep -c '&& ok "[A-Za-z.]' "$SELF")
[ "$n" = "$want" ] || { echo "FAIL: only $n of $want checks passed" >&2; exit 1; }
echo "all $n dual-boot tests passed"
