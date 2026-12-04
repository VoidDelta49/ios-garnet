#!/bin/bash
# Build garnet's iOS 16 root image from the iPhone X IPSW, in one go.
#   tools/garnet-build-root.sh [IPSW]
# default IPSW: research/ipsw/iPhone10,3_16.7.16_20H392_Restore.ipsw (20H392: the build
# tools/sweet-root-tweaks.py and kunzite's userland work target).
# Output: research/ios16-root.img (raw, sparse on disk) + research/ios16-root.simg (for
# dualboot/garnet-dualboot.sh flash-root). 65520M = 64 GiB - 16 MiB, so the kernel's log
# ring in the last 4 MiB of iosroot stays outside the volume.
# Needs: research/tools/bin (apfs-fuse, mkfs.hfsplus, fsck.hfsplus built from the AUR
# recipes as the normal user), rsync, unzip, img2simg, sudo (asks for your password; the
# copy takes 10-20 min, sudo may ask again).
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$PWD/research/tools/bin:$PATH"
ipsw=${1:-research/ipsw/iPhone10,3_16.7.16_20H392_Restore.ipsw}
dmg=research/ipsw/dmg
out=research/ios16-root.img
for t in apfs-fuse mkfs.hfsplus fsck.hfsplus rsync unzip img2simg; do
	command -v "$t" >/dev/null || { echo "missing: $t" >&2; exit 1; }
done
[ -e "$out" ] && { echo "$out exists: move it away first" >&2; exit 1; }

# OS root, SystemOS cryptex (dyld shared cache), AppOS cryptex - as in BuildManifest
os=087-86698-044.dmg sysos=087-86593-047.dmg appos=087-86715-047.dmg
mkdir -p "$dmg"
for f in $os $sysos $appos; do
	[ -s "$dmg/$f" ] || unzip -o -j "$ipsw" "$f" -d "$dmg"
done

bash tools/mkiosroot.sh "$dmg/$os" "$dmg/$sysos" "$dmg/$appos" "$out" 65520M

mnt=$(mktemp -d)
trap 'mountpoint -q "$mnt" && sudo umount "$mnt"; rmdir "$mnt" 2>/dev/null || true' EXIT
sudo mount -t hfsplus -o loop,force "$out" "$mnt"
sudo python3 tools/sweet-root-tweaks.py "$mnt"
sync
sudo umount "$mnt"
fsck.hfsplus -f -n "$out"
img2simg "$out" research/ios16-root.simg
sha256sum "$out" research/ios16-root.simg | tee research/ios16-root.sha256
echo "done: research/ios16-root.simg"
