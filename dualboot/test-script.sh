#!/bin/bash
# End-to-end test of garnet-dualboot.sh carve / status / remove / restore-gpt
# against mock adb + fastboot (dualboot/mock/) and sparse disk images.
set -euo pipefail
SELF=$(realpath "$0")
cd "$(dirname "$0")"
D=$PWD
export FAKE; FAKE=$(mktemp -d); trap 'rm -rf "$FAKE"' EXIT
export GARNET_BACKUP_DIR=$FAKE/backup
export MOCK_GPT=$D/gpt.py
mkdir -p "$FAKE/dev/block/by-name" "$FAKE/tmp" "$FAKE/bin"
cp mock/blockdev "$FAKE/bin/"
python3 gpt.py mkimage "$FAKE/dev/block/sda" 238G >/dev/null
python3 gpt.py mkimage "$FAKE/dev/block/sde" 1G --boot-lun >/dev/null
# by-name links point at "partition" files; the LUN is the name minus its digits
ln -s "$FAKE/dev/block/sda5" "$FAKE/dev/block/by-name/userdata"
printf 'ANDROID-KERNEL' > "$FAKE/dev/block/sde3"; : > "$FAKE/dev/block/sde4"
ln -s "$FAKE/dev/block/sde3" "$FAKE/dev/block/by-name/boot_a"
ln -s "$FAKE/dev/block/sde4" "$FAKE/dev/block/by-name/boot_b"
export PATH="$D/mock:$PATH"
S="bash $D/garnet-dualboot.sh"
n=0; ok() { n=$((n + 1)); echo "PASS: $*"; }

before=$(python3 gpt.py show "$FAKE/dev/block/sda" | tail -n +2)
! echo nope | $S carve >/dev/null 2>&1 && ok "carve without the typed confirmation is refused"
[ "$before" = "$(python3 gpt.py show "$FAKE/dev/block/sda" | tail -n +2)" ] && ok "...and the GPT is unchanged"

out=$(echo "WIPE ANDROID" | $S carve 2>&1) || { echo "$out"; exit 1; }
python3 gpt.py show "$FAKE/dev/block/sda" | grep -q 'iosroot .* 64.00 GiB' && ok "carve: 64 GiB iosroot on the phone's LUN"
[ -e "$FAKE/formatted" ] && ok "carve: userdata formatted afterwards"
bk=$(ls -d "$GARNET_BACKUP_DIR"/gpt-sda-before-carve-* | head -1)
[ -f "$bk/primary.bin" ] && [ -f "$bk/layout.txt" ] && ok "carve: original GPT saved in backup/"
[[ $out == *"read back OK"* ]] && ok "carve: write verified by read-back"

rm -f "$FAKE/mode"
: > "$FAKE/dev/block/sda6"; ln -s "$FAKE/dev/block/sda6" "$FAKE/dev/block/by-name/iosroot"	# the reboot after carve makes this
st=$($S status 2>&1)
[[ $st == *"boot_a  ACTIVE"* && $st == *"iosroot: present"* ]] && ok "status shows slots and iosroot"

echo bootloader > "$FAKE/mode"
truncate -s 65520M "$FAKE/ok.img"; img2simg "$FAKE/ok.img" "$FAKE/ok.simg"
truncate -s 64G "$FAKE/big.img"; img2simg "$FAKE/big.img" "$FAKE/big.simg"
$S flash-root "$FAKE/ok.simg" >/dev/null 2>&1 && ok "flash-root accepts a 64G-16M sparse image"
! $S flash-root "$FAKE/big.simg" >/dev/null 2>&1 && ok "flash-root refuses an image that covers the log ring"
rm -f "$FAKE"/*.img "$FAKE"/*.simg "$FAKE/mode"
rm "$FAKE/dev/block/by-name/iosroot"
out=$(echo "REMOVE IOS" | $S remove 2>&1) || { echo "$out"; exit 1; }
[ "$before" = "$(python3 gpt.py show "$FAKE/dev/block/sda" | tail -n +2)" ] && ok "remove: original layout back"
[ "$(cat "$FAKE/dev/block/sde4")" = ANDROID-KERNEL ] && ok "remove: Android's boot copied over the shim slot"

rb=$(ls -d "$GARNET_BACKUP_DIR"/gpt-sda-before-carve-* | head -1)
echo RESTORE | $S restore-gpt "$rb" >/dev/null 2>&1
[ "$before" = "$(python3 gpt.py show "$FAKE/dev/block/sda" | tail -n +2)" ] && ok "restore-gpt writes the saved table back"

want=$(grep -c '&& ok "[A-Za-z.]' "$SELF")
[ "$n" = "$want" ] || { echo "FAIL: only $n of $want checks passed" >&2; exit 1; }
echo "all $n script tests passed"
