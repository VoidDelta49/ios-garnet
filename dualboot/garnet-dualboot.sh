#!/bin/bash
# garnet dual boot: Android on its slot, iOS (the shim) in the other slot's
# boot partition, the iOS root in its own 64 GiB GPT partition "iosroot"
# carved from the end of userdata. See dualboot/README.md for the full story.
#
#   garnet-dualboot.sh check                 what the phone looks like, changes nothing
#   garnet-dualboot.sh dump                  live FDT + partition list -> dtb/, board report
#   garnet-dualboot.sh backup                GPTs of every LUN + calibration partitions -> backup/
#   garnet-dualboot.sh carve [SIZE]          make iosroot (default 64G)  ** WIPES ANDROID DATA ONCE **
#   garnet-dualboot.sh copy-slot             copy firmware of Android's slot to the other slot
#   garnet-dualboot.sh flash-shim IMG        shim boot image -> boot of the non-Android slot
#   garnet-dualboot.sh flash-root SIMG       iOS root image -> iosroot
#   garnet-dualboot.sh module                push the Magisk/KernelSU module zip to the phone
#   garnet-dualboot.sh status                slot state (needs root)
#   garnet-dualboot.sh remove [--format]     delete iosroot, give the space back to userdata
#   garnet-dualboot.sh restore-gpt DIR       put back a GPT saved by backup/carve/remove
#
# Phone-side steps need a root shell: rooted Android (Magisk/KernelSU, `su`)
# or a recovery whose adb shell is root. fastboot steps need the bootloader.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
GPT="python3 $ROOT/dualboot/gpt.py"
SIZE_DEFAULT=64G
BACKUP=${GARNET_BACKUP_DIR:-$ROOT/backup}

say()  { printf '\033[1m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33m!!  %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[31mxx  %s\033[0m\n' "$*" >&2; exit 1; }
confirm() {  # confirm "TEXT" "what happens"
	printf '\n\033[31m%s\033[0m\nType "%s" to continue: ' "$2" "$1"
	local a; read -r a
	[ "$a" = "$1" ] || die "not confirmed, nothing changed"
}

# ---------------- phone access ----------------
adb_state() { adb get-state 2>/dev/null || true; }
need_adb() { [ "$(adb_state)" = device ] || die "no adb device (USB debugging on, or a recovery with adb)"; }
ROOTMODE=
rsh() {  # rsh 'command' : run as root on the phone, stdout binary-safe
	need_adb
	if [ -z "$ROOTMODE" ]; then
		if [ "$(adb shell id -u 2>/dev/null | tr -d '\r')" = 0 ]; then ROOTMODE=adb
		elif [ "$(adb shell su -c id -u 2>/dev/null | tr -d '\r')" = 0 ]; then ROOTMODE=su
		else die "no root shell: root Android (Magisk/KernelSU) and allow Shell, or use a root recovery"; fi
	fi
	case "$1" in *"'"*) die "internal: rsh command must not contain single quotes";; esac
	if [ $ROOTMODE = adb ]; then adb exec-out "$1"; else adb exec-out "su -c '$1'"; fi
}
rsh1() { rsh "$1" | tr -d '\r'; }
phone_tmp() { if rsh1 'test -d /data/local/tmp && touch /data/local/tmp/.w && echo y' 2>/dev/null | grep -q y; then echo /data/local/tmp; else echo /tmp; fi; }

check_garnet_adb() {
	local d; d=$(adb shell getprop ro.product.device 2>/dev/null | tr -d '\r')
	[ -z "$d" ] && d=$(adb shell getprop ro.product.vendor.device 2>/dev/null | tr -d '\r')
	case "$d" in garnet|garnetp) ;; *) die "this is '$d', not garnet (Redmi Note 13 Pro 5G / POCO X6 5G)";; esac
}
need_fastboot() {
	fastboot devices 2>/dev/null | grep -q . || die "no fastboot device (Power + Volume down)"
	local p; p=$(fastboot getvar product 2>&1 | awk '/^product:/{print $2}')
	case "$p" in garnet|garnetp) ;; *) die "fastboot product is '$p', not garnet";; esac
	fastboot getvar unlocked 2>&1 | grep -q 'unlocked: yes' || die "bootloader is locked"
}
fb_var() { fastboot getvar "$1" 2>&1 | awk -v k="$1:" '$1==k{print $2}'; }
to_fastboot() {
	if fastboot devices 2>/dev/null | grep -q .; then return; fi
	say "rebooting to the bootloader"; adb reboot bootloader
	for _ in $(seq 60); do fastboot devices 2>/dev/null | grep -q . && return; sleep 1; done
	die "phone did not show up in fastboot"
}

# ---------------- GPT shadow of a LUN ----------------
# Pull the first and last 64 sectors of LUN into a sparse local file of the
# LUN's size, so gpt.py can work on it like on the real disk; write back
# exactly the GPT sectors afterwards.
LUN= SS= NSECT= WORK=
shadow_pull() {  # shadow_pull PARTNAME
	local part; part=$(rsh1 "readlink -f /dev/block/by-name/$1")
	[ -n "$part" ] || die "no /dev/block/by-name/$1"
	LUN=$(echo "$part" | sed 's/[0-9]*$//')
	SS=$(rsh1 "blockdev --getss $LUN"); local bytes; bytes=$(rsh1 "blockdev --getsize64 $LUN")
	NSECT=$((bytes / SS))
	WORK=$(mktemp -d); mkdir -p "$WORK"
	rsh "dd if=$LUN bs=$SS count=64 2>/dev/null" > "$WORK/front.bin"
	rsh "dd if=$LUN bs=$SS skip=$((NSECT - 64)) count=64 2>/dev/null" > "$WORK/back.bin"
	[ "$(stat -c %s "$WORK/front.bin")" = $((64 * SS)) ] && [ "$(stat -c %s "$WORK/back.bin")" = $((64 * SS)) ] \
		|| die "short read of the GPT from $LUN"
	python3 - "$WORK/shadow.img" "$bytes" "$WORK/front.bin" "$WORK/back.bin" <<'PY'
import sys
out, size, front, back = sys.argv[1], int(sys.argv[2]), open(sys.argv[3], 'rb').read(), open(sys.argv[4], 'rb').read()
with open(out, 'wb') as f:
    f.truncate(size); f.write(front); f.seek(size - len(back)); f.write(back)
PY
	cp --sparse=always "$WORK/shadow.img" "$WORK/original.img"
	say "$1 is on $LUN ($((bytes >> 30)) GiB, ${SS}-byte sectors)"
}
save_gpt() {  # save_gpt TAG : keep the exact original GPT sectors under backup/
	local dir; dir="$BACKUP/gpt-$(basename "$LUN")-$1-$(date +%Y%m%d-%H%M%S)"
	mkdir -p "$dir"
	read -r pf pc bf bc < <($GPT regions "$WORK/original.img" --sector "$SS")
	dd if="$WORK/original.img" of="$dir/primary.bin" bs="$SS" skip="$pf" count="$pc" status=none
	dd if="$WORK/original.img" of="$dir/backup.bin" bs="$SS" skip="$bf" count="$bc" status=none
	printf 'lun=%s\nss=%s\nnsect=%s\nprimary=%s %s\nbackup=%s %s\n' "$LUN" "$SS" "$NSECT" "$pf" "$pc" "$bf" "$bc" > "$dir/layout.txt"
	$GPT show "$WORK/original.img" --sector "$SS" > "$dir/table.txt"
	say "original GPT saved in $dir (restore: $0 restore-gpt $dir)"
}
shadow_push() {  # write the GPT sectors of the shadow back to the phone, then verify
	local tmp; tmp=$(phone_tmp)
	read -r pf pc bf bc < <($GPT regions "$WORK/shadow.img" --sector "$SS")
	dd if="$WORK/shadow.img" of="$WORK/p.bin" bs="$SS" skip="$pf" count="$pc" status=none
	dd if="$WORK/shadow.img" of="$WORK/b.bin" bs="$SS" skip="$bf" count="$bc" status=none
	adb push -q "$WORK/p.bin" "$WORK/b.bin" "$tmp/" >/dev/null
	# backup copy first: if anything dies half way, the primary is still the old, valid one
	rsh "dd if=$tmp/b.bin of=$LUN bs=$SS seek=$bf conv=notrunc,fsync 2>&1 && dd if=$tmp/p.bin of=$LUN bs=$SS seek=$pf conv=notrunc,fsync 2>&1 && sync && rm $tmp/p.bin $tmp/b.bin" >/dev/null
	rsh "dd if=$LUN bs=$SS skip=$pf count=$pc 2>/dev/null" | cmp -s - "$WORK/p.bin" || die "VERIFY FAILED (primary GPT) - do not reboot; restore-gpt from backup/"
	rsh "dd if=$LUN bs=$SS skip=$bf count=$bc 2>/dev/null" | cmp -s - "$WORK/b.bin" || die "VERIFY FAILED (backup GPT) - do not reboot; restore-gpt from backup/"
	say "GPT written and read back OK"
}

# ---------------- commands ----------------
cmd_check() {
	if [ "$(adb_state)" = device ]; then
		check_garnet_adb
		say "adb: garnet, slot $(adb shell getprop ro.boot.slot_suffix | tr -d '\r'), Android $(adb shell getprop ro.build.version.release | tr -d '\r')"
		shadow_pull userdata
		$GPT show "$WORK/shadow.img" --sector "$SS"
		[ "$LUN" = /dev/block/sda ] || warn "userdata is on $LUN, not LUN 0: the kernel's UFS driver only reads LUN 0 (needs a patch)"
	elif fastboot devices | grep -q .; then
		need_fastboot
		say "fastboot: garnet, unlocked, current slot $(fb_var current-slot)"
		for p in userdata iosroot boot_a boot_b; do echo "  $p: $(fb_var partition-size:$p)"; done
	else die "no phone over adb or fastboot"; fi
}

cmd_dump() {
	check_garnet_adb
	mkdir -p "$ROOT/dtb"
	rsh 'cat /sys/firmware/fdt' > "$ROOT/dtb/garnet-live.dtb"
	rsh 'ls -l /dev/block/by-name/; cat /proc/partitions; cat /proc/cmdline; cat /proc/cpuinfo' > "$ROOT/dtb/garnet-info.txt"
	say "saved dtb/garnet-live.dtb and dtb/garnet-info.txt (kept out of git: serial numbers)"
	python3 "$ROOT/tools/fdtinfo.py" "$ROOT/dtb/garnet-live.dtb" --json "$ROOT/dtb/garnet-board.json" > "$ROOT/dtb/garnet-report.json"
	say "report: dtb/garnet-report.json; profile draft: dtb/garnet-board.json"
	say "review it, then: cp dtb/garnet-board.json boards/garnet.json"
	grep -o 'msm_drm.dsi_display0=[^ ]*' "$ROOT/dtb/garnet-info.txt" || true
}

cmd_backup() {
	check_garnet_adb
	local dir; dir="$BACKUP/full-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$dir"
	for p in persist modemst1 modemst2 fsg fsc boot_a boot_b init_boot_a init_boot_b vendor_boot_a vendor_boot_b dtbo_a dtbo_b vbmeta_a vbmeta_b vbmeta_system_a vbmeta_system_b; do
		if rsh1 "test -e /dev/block/by-name/$p && echo y" | grep -q y; then
			rsh "dd if=/dev/block/by-name/$p bs=1M 2>/dev/null" > "$dir/$p.img"; echo "  $p.img $(du -h "$dir/$p.img" | cut -f1)"
		fi
	done
	for lun in $(rsh1 'ls -d /dev/block/sd[a-z] 2>/dev/null'); do
		local ss; ss=$(rsh1 "blockdev --getss $lun"); local n=$(( $(rsh1 "blockdev --getsize64 $lun") / ss ))
		rsh "dd if=$lun bs=$ss count=64 2>/dev/null" > "$dir/$(basename "$lun")-front.bin"
		rsh "dd if=$lun bs=$ss skip=$((n - 64)) count=64 2>/dev/null" > "$dir/$(basename "$lun")-back.bin"
		echo "  $(basename "$lun") GPT"
	done
	say "saved in $dir - copy it somewhere safe: persist/modemst hold calibration and IMEI data"
}

cmd_carve() {
	local size=${1:-$SIZE_DEFAULT}
	check_garnet_adb
	shadow_pull userdata
	[ "$LUN" = /dev/block/sda ] || warn "userdata is on $LUN, not LUN 0: the kernel's UFS root driver reads LUN 0 only"
	cp --sparse=always "$WORK/shadow.img" "$WORK/plan.img"
	say "planned layout:"
	$GPT carve "$WORK/plan.img" --size "$size" --sector "$SS" | sed 's/^/    /'
	confirm "WIPE ANDROID" "This shrinks userdata by $size. Android's f2fs cannot shrink, so ALL ANDROID DATA
(apps, photos, accounts, internal storage) WILL BE ERASED by a format right after.
Back up first (and copy backup/ off this PC folder). Bootloader, boot, modem and
persist partitions are not touched; the old GPT is saved and can be restored."
	save_gpt before-carve
	$GPT carve "$WORK/shadow.img" --size "$size" --sector "$SS" >/dev/null
	shadow_push
	to_fastboot; need_fastboot
	[ -n "$(fb_var partition-size:iosroot)" ] || die "the bootloader does not see iosroot - restore-gpt and report this"
	say "iosroot: $(fb_var partition-size:iosroot) bytes; formatting userdata + metadata (fastboot -w)"
	fastboot -w
	say "done. Next: fastboot reboot, set Android up again, re-root it (Magisk/KernelSU app), then:"
	echo "    $0 copy-slot && $0 flash-shim shim/out/shim-boot.img && $0 flash-root ios16-root.simg && $0 module"
}

cmd_copy_slot() {
	check_garnet_adb
	local act; act=$(adb shell getprop ro.boot.slot_suffix | tr -d '\r')
	local oth; case "$act" in _a) oth=_b;; _b) oth=_a;; *) die "no slot suffix";; esac
	say "Android runs on slot ${act#_}; copying its firmware to slot ${oth#_} (boot$oth is left for the shim)"
	local list="" p
	for p in $(rsh1 "ls /dev/block/by-name/ | grep -e ${act}\$"); do
		local base=${p%"$act"}
		[ "$base" = boot ] && continue
		rsh1 "test -e /dev/block/by-name/$base$oth && echo y" | grep -q y || continue
		local s1 s2; s1=$(rsh1 "blockdev --getsize64 /dev/block/by-name/$p"); s2=$(rsh1 "blockdev --getsize64 /dev/block/by-name/$base$oth")
		[ "$s1" = "$s2" ] || { warn "skip $base: sizes differ"; continue; }
		list="$list $base"
	done
	echo "  will copy:$list"
	confirm "COPY" "Overwrites the slot-${oth#_} copies of these partitions with slot ${act#_}'s (what ROM installers call
'copy partitions'). It keeps the bootloader chain consistent when the phone starts slot ${oth#_} for iOS."
	for p in $list; do
		rsh "dd if=/dev/block/by-name/$p$act of=/dev/block/by-name/$p$oth bs=1M conv=fsync 2>/dev/null" >/dev/null
		rsh "cmp /dev/block/by-name/$p$act /dev/block/by-name/$p$oth >/dev/null && echo ok" | grep -q ok || die "verify failed for $p"
		echo "  $p ok"
	done
	say "slot ${oth#_} firmware now matches slot ${act#_}"
}

cmd_flash_shim() {
	local img=${1:?usage: flash-shim shim/out/shim-boot.img}
	[ -f "$img" ] || die "$img not found (build it: BOARD=garnet shim/build.sh PAYLOAD)"
	dd if="$img" bs=1 skip=44 count=64 status=none | grep -q garnet_ios_shim || die "$img is not a garnet shim image (no marker)"
	to_fastboot; need_fastboot
	local cur oth; cur=$(fb_var current-slot)
	case "$cur" in a) oth=b;; b) oth=a;; *) die "current slot '$cur'?";; esac
	say "Android is on slot $cur: flashing the shim to boot_$oth"
	fastboot flash "boot_$oth" "$img"
	say "done (the active slot is still $cur: Android boots as usual)"
}

cmd_flash_root() {
	local img=${1:?usage: flash-root ios16-root.simg}
	[ -f "$img" ] || die "$img not found"
	to_fastboot; need_fastboot
	local ps; ps=$(fb_var partition-size:iosroot)
	[ -n "$ps" ] || die "no iosroot partition: run carve first"
	# the kernel keeps its log ring in the partition's last 4 MiB + 4 KiB: the HFS+ volume must end before it
	local vol; vol=$(python3 -c '
import struct, sys, os
h = open(sys.argv[1], "rb").read(28)
if h[:4] == b"\x3a\xff\x26\xed":      # Android sparse image: blk_sz * total_blks
    print(struct.unpack_from("<I", h, 12)[0] * struct.unpack_from("<I", h, 16)[0])
else:
    print(os.path.getsize(sys.argv[1]))' "$img")
	[ "$vol" -le $(( ps - 8 * 1024 * 1024 )) ] || die "image is $((vol >> 20)) MiB, iosroot is $((ps >> 20)) MiB: build it 16 MiB smaller (mkiosroot.sh ... 65520M) so the log ring at the end stays free"
	say "flashing $img to iosroot ($((ps >> 30)) GiB); about 10 minutes, do not unplug"
	fastboot -S 512M flash iosroot "$img"
	say "done. If fastboot hangs afterwards (Xiaomi does that), hold Power + Volume down"
}

cmd_module() {
	bash "$ROOT/dualboot/build.sh" >/dev/null
	adb push "$ROOT/dualboot/out/garnet-dualboot-module.zip" /sdcard/Download/
	say "install /sdcard/Download/garnet-dualboot-module.zip in Magisk or KernelSU, reboot,"
	say "then use the module's Action button (or: adb shell su -c reboot-ios)"
}

cmd_status() {
	check_garnet_adb
	bash "$ROOT/dualboot/build.sh" >/dev/null
	local tmp; tmp=$(phone_tmp)
	adb push -q "$ROOT/dualboot/out/slotswitch" "$tmp/slotswitch" >/dev/null
	local part; part=$(rsh1 'readlink -f /dev/block/by-name/boot_a')
	rsh "chmod 755 $tmp/slotswitch && $tmp/slotswitch $(echo "$part" | sed 's/[0-9]*$//') status"
	rsh1 "test -e /dev/block/by-name/iosroot && echo iosroot: present || echo iosroot: none"
}

cmd_remove() {
	local format=0; [ "${1:-}" = --format ] && format=1
	check_garnet_adb
	local act; act=$(adb shell getprop ro.boot.slot_suffix | tr -d '\r')
	local oth; case "$act" in _a) oth=_b;; _b) oth=_a;; *) die "no slot suffix";; esac
	shadow_pull userdata
	cp --sparse=always "$WORK/shadow.img" "$WORK/plan.img"
	say "planned layout:"
	$GPT remove "$WORK/plan.img" --sector "$SS" | sed 's/^/    /'
	local msg="Deletes iosroot (the iOS system and everything in it), gives its space back to userdata
and puts Android's boot$act into boot$oth in place of the shim."
	if [ $format = 1 ]; then msg="$msg
--format: Android data is ERASED afterwards so f2fs can use the reclaimed space."
	else msg="$msg
Android data is kept; f2fs keeps its current size until the next format (--format) or resize.f2fs."; fi
	confirm "REMOVE IOS" "$msg"
	# cancel a pending one-shot switch, then restore a real Android kernel in the other slot
	local tmp; tmp=$(phone_tmp)
	bash "$ROOT/dualboot/build.sh" >/dev/null
	adb push -q "$ROOT/dualboot/out/slotswitch" "$tmp/slotswitch" >/dev/null
	local blun; blun=$(rsh1 'readlink -f /dev/block/by-name/boot_a' | sed 's/[0-9]*$//')
	rsh "chmod 755 $tmp/slotswitch && $tmp/slotswitch $blun android" || die "could not reset the slots"
	rsh "dd if=/dev/block/by-name/boot$act of=/dev/block/by-name/boot$oth bs=1M conv=fsync 2>/dev/null" >/dev/null
	save_gpt before-remove
	$GPT remove "$WORK/shadow.img" --sector "$SS" >/dev/null
	shadow_push
	if [ $format = 1 ]; then
		to_fastboot; need_fastboot; fastboot -w
		say "removed and formatted; fastboot reboot"
	else
		say "removed. Reboot when convenient; uninstall the garnet_dualboot module in Magisk/KernelSU"
	fi
}

cmd_restore_gpt() {
	local dir=${1:?usage: restore-gpt backup/gpt-...}
	[ -f "$dir/layout.txt" ] || die "$dir/layout.txt missing"
	local lun ss nsect
	lun=$(sed -n 's/^lun=//p' "$dir/layout.txt"); ss=$(sed -n 's/^ss=//p' "$dir/layout.txt")
	nsect=$(sed -n 's/^nsect=//p' "$dir/layout.txt")
	read -r pf pc <<<"$(sed -n 's/^primary=//p' "$dir/layout.txt")"
	read -r bf bc <<<"$(sed -n 's/^backup=//p' "$dir/layout.txt")"
	check_garnet_adb
	[ $(( $(rsh1 "blockdev --getsize64 $lun") / ss )) = "$nsect" ] || die "$lun has a different size than when saved"
	cat "$dir/table.txt"
	confirm "RESTORE" "Writes this saved partition table back to $lun."
	local tmp; tmp=$(phone_tmp)
	adb push -q "$dir/primary.bin" "$dir/backup.bin" "$tmp/" >/dev/null
	rsh "dd if=$tmp/backup.bin of=$lun bs=$ss seek=$bf conv=notrunc,fsync 2>&1 && dd if=$tmp/primary.bin of=$lun bs=$ss seek=$pf conv=notrunc,fsync 2>&1 && sync" >/dev/null
	rsh "dd if=$lun bs=$ss skip=$pf count=$pc 2>/dev/null" | cmp -s - "$dir/primary.bin" || die "verify failed"
	say "restored; reboot to the bootloader before using the partitions"
}

case "${1:-}" in
check) cmd_check ;;
dump) cmd_dump ;;
backup) cmd_backup ;;
carve) shift; cmd_carve "$@" ;;
copy-slot) cmd_copy_slot ;;
flash-shim) shift; cmd_flash_shim "$@" ;;
flash-root) shift; cmd_flash_root "$@" ;;
module) cmd_module ;;
status) cmd_status ;;
remove) shift; cmd_remove "$@" ;;
restore-gpt) shift; cmd_restore_gpt "$@" ;;
*) sed -n '2,22p' "$0"; exit 1 ;;
esac
