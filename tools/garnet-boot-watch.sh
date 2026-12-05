#!/bin/bash
# RAM-boot one GPU probe image and log it: p-cycle.sh IMAGE LOGNAME
# Waits for the phone in fastboot (menu -> Fastboot), checks slot A, `fastboot boot`, then logs UDP 5140
# until "SWEET KGPU: run over", a crashdump (reset with sahara-crashdump quick) or 15 min.
set -u
IMG=${1:?image}
NAME=${2:?name}
cd /home/mja/Downloads/iosgarnet/ios-garnet || exit 9
LOG=backup/ios-boot-$NAME-$(date +%Y%m%d).log
say() { echo "== $* ($(date +%T))"; }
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
trap 'kill $lpid 2>/dev/null' EXIT
say "log $LOG; waiting for fastboot (menu -> Fastboot)"
for i in $(seq 900); do fastboot devices 2>/dev/null | grep -q fastboot && break; sleep 2; done
fastboot devices | grep -q fastboot || { say "no fastboot device after 30 min"; exit 1; }
sleep 2
f1=$(fastboot getvar slot-unbootable:a 2>&1 | head -1)
f2=$(fastboot getvar slot-successful:a 2>&1 | head -1)
f3=$(fastboot getvar current-slot 2>&1 | head -1)
echo "$f1 / $f2 / $f3"
case "$f1$f2" in *"unbootable:a: no"*"successful:a: yes"*) ;; *) say "slot A not healthy: not booting"; exit 8;; esac
say "fastboot boot $IMG"
fastboot boot "$IMG" 2>&1 | tail -2
res=timeout
last=0; still=0
for i in $(seq 300); do
	if grep -aqE "${END:-SWEET KGPU: run over}" "$LOG" 2>/dev/null; then res=done; break; fi
	if lsusb | grep -q 05c6:900e; then res=crash; break; fi
	# a silent stop (P1: panic, log and ping dead) after the GPU run started: 90 s without new log bytes
	size=$(stat -c %s "$LOG" 2>/dev/null || echo 0)
	if [ "$size" = "$last" ]; then still=$((still + 3)); else still=0; last=$size; fi
	if [ $still -ge 90 ] && grep -aq "SWEET KGPU: steps" "$LOG"; then res=stalled; break; fi
	sleep 3
done
say "result: $res"
if [ $res = crash ]; then
	sleep 2
	python3 -I tools/sahara-crashdump.py quick 2>&1 | grep -v "^0x"
else
	sleep 30
fi
say "GPU lines: $(grep -ac 'SWEET KGPU' "$LOG")"
