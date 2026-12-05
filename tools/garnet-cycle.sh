#!/bin/bash
# Unattended garnet touch test cycle: CI kernel -> boot image gN -> RAM boot -> live log -> recovery.
#   tools/garnet-cycle.sh RUN_ID N "string the kernel must contain" [all|build|boot]
#     all (default) = build, then boot;  build = stop after the image;  boot = use the existing image.
#   RELEASE=1 omits the test-only sweettouchfailreboot=1 (everyday image).
# Nothing is flashed: the phone goes Android -> fastboot (adb reboot bootloader) -> `fastboot boot`.
# Slot A must read unbootable=no, successful=yes, or nothing is booted.
# Recovery: a crash (USB 05c6:900e) is read and reset with tools/sahara-crashdump.py quick (needs the
# udev uaccess rule for 05c6:900e); a failed touch bring-up reboots itself (sweettouchfailreboot=1).
# If touch comes up, iOS is left running and the log is kept until the phone's USB link goes away.
# Host network: an in-memory NetworkManager profile (never saved) gives the phone's USB Ethernet
# 192.168.7.1; `nmcli con delete sweet-usbnet-tmp` removes it.
set -u
R=${1:?usage: garnet-cycle.sh RUN_ID N STRING [all|build|boot]}
N=${2:?N}
S=${3:?STRING}
MODE=${4:-all}
REPO=VoidDelta49/ios-garnet
cd "$(dirname "$0")/.." || exit 9
DAY=$(date +%Y%m%d)
LOG=backup/ios-boot-g$N-$DAY.log
RING=backup/ios-ring-g$N-$DAY.txt
CMDLINE='debug=0xc serial=3 cpus=8 keepsyms=1 -noprogress rd=ufsroot0 ufsroot=iosroot unentitled_ios_sim_launch=1 ignition_level=1 wdt_test=no_user_checkin ufsrw=1 rootrw=1 launchd_unsecure_cache=1 wdt=-1 sweetfb_noconsole=1 sweetfb_hz=30 sweetfb_stayon=1 ufslogsecs=1 sweettouch=2 sweetusb=2'
# Test images reboot back to Android when the touch bring-up fails; RELEASE=1 builds the everyday image.
[ "${RELEASE:-0}" = 1 ] || CMDLINE="$CMDLINE sweettouchfailreboot=1"

say() { echo "== $* ($(date +%T))"; }

ci_wait() {
	local try c
	for try in 1 2 3 4; do
		gh run watch "$R" -R $REPO -i 30 >/dev/null 2>&1
		c=$(gh run view "$R" -R $REPO --json conclusion -q .conclusion)
		say "CI run $R: $c"
		[ "$c" = success ] && return 0
		gh run view "$R" -R $REPO 2>&1 | grep -q "not acquired" || return 1
		gh workflow run xnu.yml -R $REPO --ref garnet >/dev/null
		sleep 10
		R=$(gh run list -R $REPO -w xnu.yml -L 1 --json databaseId -q '.[0].databaseId')
		say "no macOS runner was free: re-queued as run $R"
	done
	return 1
}

build() {
	ci_wait || { say "CI failed"; exit 1; }
	rm -rf "xnu/out-g$N"
	gh run download "$R" -R $REPO -n xnu-kernel -D "xnu/out-g$N" || exit 2
	(cd "xnu/out-g$N" && sha256sum -c --quiet SHA256SUMS) || exit 3
	strings "xnu/out-g$N/kernel.development.sweet" | grep -qF "$S" || { say "kernel lacks: $S"; exit 4; }
	python3 tools/mkpayload.py "xnu/out-g$N/kernel.development.sweet" shim/out/garnet-ios.adt \
		"shim/out/payload-g$N.bin" --cmdline "$CMDLINE" >/dev/null || exit 5
	(cd shim && ./build.sh "../shim/out/payload-g$N.bin" >/dev/null 2>&1 && cp out/shim-boot.img "out/shim-boot-g$N.img") || exit 6
	say "g$N ready: sha256 $(sha256sum "shim/out/shim-boot-g$N.img" | cut -c1-16)"
}

phone_mode() {
	if lsusb | grep -q 05c6:900e; then echo crashdump
	elif fastboot devices | grep -q fastboot; then echo fastboot
	elif adb devices | grep -q "device$"; then echo android
	else echo none; fi
}

recover_android() {
	local i m
	for i in $(seq 120); do
		m=$(phone_mode)
		[ "$m" = android ] && break
		if [ "$m" = crashdump ]; then
			say "crashdump: reading the reset registers, then resetting"
			sleep 2
			python3 -I tools/sahara-crashdump.py quick 2>&1 | grep -v "^0x"
			sleep 10
		fi
		sleep 3
	done
	[ "$(phone_mode)" = android ] || { say "phone not back in Android"; return 1; }
	for i in $(seq 90); do
		[ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ] && break
		sleep 2
	done
	for i in $(seq 60); do adb shell su -c id 2>/dev/null | grep -q "uid=0" && break; sleep 3; done   # KernelSU is late
	tools/sweet-log-pull.sh "$RING" 2>&1 | tail -1
	say "phone back in Android"
}

boot() {
	local i m f1 f2 f3 res
	lpid=
	[ -f "shim/out/shim-boot-g$N.img" ] || { say "no shim/out/shim-boot-g$N.img"; exit 7; }
	nmcli -g NAME connection show | grep -qx sweet-usbnet-tmp || nmcli connection add save no type ethernet \
		con-name sweet-usbnet-tmp ifname '*' ethernet.mac-address 02:00:5e:77:ee:01 ipv4.method manual \
		ipv4.addresses 192.168.7.1/24 ipv6.method disabled connection.autoconnect yes >/dev/null
	python3 -I -c '
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", 5140))
f = open(sys.argv[1], "ab")
while True:
    d, _ = s.recvfrom(65535); f.write(d); f.flush()
' "$LOG" &
	lpid=$!
	trap '[ -n "$lpid" ] && kill $lpid 2>/dev/null' EXIT
	say "waiting for the phone in Android or fastboot"
	for i in $(seq 900); do
		m=$(phone_mode)
		[ "$m" = android ] || [ "$m" = fastboot ] && break
		sleep 2
	done
	[ "$(phone_mode)" = android ] && adb reboot bootloader
	for i in $(seq 60); do [ "$(phone_mode)" = fastboot ] && break; sleep 1; done
	f1=$(fastboot getvar slot-unbootable:a 2>&1 | head -1)
	f2=$(fastboot getvar slot-successful:a 2>&1 | head -1)
	f3=$(fastboot getvar slot-retry-count:a 2>&1 | head -1)
	echo "$f1 / $f2 / $f3"
	case "$f1$f2" in *"unbootable:a: no"*"successful:a: yes"*) ;; *) say "slot A not healthy: not booting"; exit 8;; esac
	say "boot g$N"
	fastboot boot "shim/out/shim-boot-g$N.img" 2>&1 | tail -1
	res=timeout
	for i in $(seq 200); do
		if grep -aq "polling IRQ GPIO98" "$LOG" 2>/dev/null; then res=touch; break; fi
		if grep -aqE "FT3683G probe err|stopping|bring-up failed" "$LOG" 2>/dev/null; then res=failed; break; fi
		if [ "$(phone_mode)" = crashdump ]; then res=crash; break; fi
		sleep 3
	done
	say "result: $res"
	grep -a "SWEET TOUCH" "$LOG" | grep -aE "selftest|lock|first transfer|FT probe|probe err|xfer failed|polling|stopping|down id" | head -30
	case $res in
	touch)
		say "TOUCH IS UP: iOS left running; logging until the phone's USB link goes away"
		for i in $(seq 1200); do ip link show enp101s0f3u2 >/dev/null 2>&1 || break; sleep 3; done
		;;
	failed|crash|timeout)
		sleep 15
		recover_android
		;;
	esac
}

case $MODE in
all) build; boot ;;
build) build ;;
boot) boot ;;
*) echo "mode: all|build|boot"; exit 9 ;;
esac
