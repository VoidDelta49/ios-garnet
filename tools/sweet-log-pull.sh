#!/bin/sh
# Read the SWEET console log (kernel patch 0047): the last 1025 blocks (4 KiB)
# of the iOS root partition. Only reads.
#   tools/sweet-log-pull.sh OUT.txt
# garnet dual boot: the root is "iosroot", and after any iOS session the phone
# is back in Android, so this works from rooted Android (su) as well as from a
# root recovery. LOGPART=userdata for single-boot installs (sweet/topaz/kunzite).
set -eu
out=${1:?usage: sweet-log-pull.sh OUT.txt}
part=${LOGPART:-iosroot}
if [ "$(adb shell id -u | tr -d '\r')" = 0 ]; then run() { adb exec-out "$1"; }
else run() { adb exec-out "su -c \"$1\""; }; fi
dev=$(run "readlink -f /dev/block/by-name/$part" | tr -d '\r')
[ -n "$dev" ] && [ "$dev" != "/dev/block/by-name/$part" ] || { echo "$part block device not found" >&2; exit 1; }
bytes=$(run "blockdev --getsize64 $dev" | tr -d '\r')
skip=$((bytes / 4096 - 1025))
run "dd if=$dev bs=4096 skip=$skip count=1025 2>/dev/null" > "$out.bin"
echo "$dev: $bytes bytes, read blocks $skip.. ($(wc -c < "$out.bin" | tr -d " ") bytes)" >&2
python3 "$(dirname "$0")/sweet-log.py" "$out.bin" "$out"
