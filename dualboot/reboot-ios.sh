#!/system/bin/sh
# Reboot into iOS once (garnet dual boot). Runs on the phone as root.
#
#   reboot-ios            reboot into iOS; the boot after that is Android again
#   reboot-ios 3          three iOS boots before falling back
#   reboot-ios --status   show both slots, change nothing
#   reboot-ios --cancel   undo a pending switch without rebooting
#
# Installed by the Magisk/KernelSU module (its action button runs this), or
# by hand: adb push dualboot/out/slotswitch dualboot/reboot-ios.sh /data/local/tmp/
set -u
HERE=${0%/*}
SW=$HERE/slotswitch
[ -x "$SW" ] || SW=/data/adb/modules/garnet_dualboot/slotswitch
[ -x "$SW" ] || { echo "slotswitch binary not found next to $0"; exit 1; }
[ "$(id -u)" = 0 ] || { echo "needs root (su)"; exit 1; }

act=$(getprop ro.boot.slot_suffix)
case "$act" in _a) ios=_b ;; _b) ios=_a ;; *) echo "not an A/B device?"; exit 1 ;; esac

part=$(readlink -f /dev/block/by-name/boot_a)
lun=$(echo "$part" | sed 's/[0-9]*$//')
[ -b "$lun" ] || { echo "cannot find the LUN of boot_a ($part)"; exit 1; }

case "${1:-}" in
--status) exec "$SW" "$lun" status ;;
esac

# DISABLED (2026-12-05): flipping only the boot_a/boot_b attribute bits is WRONG on Qualcomm ABL.
# A real slot switch also swaps the partition TYPE GUIDs of every _a/_b pair (SwitchPtnSlots) and the
# UFS boot LUN; ABL's ValidateSlotGuids() refuses to boot a slot whose boot_x and abl_x GUIDs are
# equal (both the inactive 77036cd4-03d5-42bb-8ed1-37e5a88baa34) or whose boot LUN does not match.
# On garnet this left the phone in fastboot ("Failed to load image from partition: Device Error")
# and every ABL slot command keeps the mismatch. See NOTES.md, "DUAL BOOT FIRST SWITCH".
echo "reboot-ios is disabled: the attribute-only slot switch breaks Qualcomm ABL (see NOTES.md)."
exit 1

# An unfinished Virtual A/B update (OTA waiting for reboot or merging) must not be
# disturbed: switching slots in the middle of one can lose the update.
if [ -e /metadata/ota/snapshot-boot ] || [ -n "$(ls /metadata/ota/snapshots 2>/dev/null)" ]; then
	echo "an Android update is pending or merging: finish it (reboot normally) first"
	exit 1
fi
# The iOS slot must hold our shim, not Android (an OTA writes the inactive slot).
if ! dd if=/dev/block/by-name/boot$ios bs=1 skip=44 count=64 2>/dev/null | grep -q garnet_ios_shim; then
	echo "boot$ios does not hold the iOS shim (an OTA may have replaced it)."
	echo "Re-flash it from the PC: dualboot/garnet-dualboot.sh flash-shim shim/out/shim-boot.img"
	exit 1
fi

"$SW" "$lun" ios-once "${1:-1}" || exit 1
sync
echo "rebooting into iOS (boot$ios); the next reboot after that returns to Android"
sleep 1
reboot
