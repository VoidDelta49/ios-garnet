#!/bin/bash
# Live progress bar for tools/garnet-build-root.sh, read from its log.
#   tools/build-progress.sh [LOG]   (default research/ios16-root-build.log)
cd "$(dirname "$0")/.."
log=${1:-research/ios16-root-build.log}
names=("unpack DMGs" "copy iOS root" "copy dyld cryptex" "copy app cryptex" "link cryptex files" "root tweaks" "filesystem check" "sparse image" "done")
while :; do
	s=0
	grep -q 'dmg/087-86715-047.dmg' "$log" 2>/dev/null && s=1
	grep -q 'os/root ->' "$log" && s=1
	grep -q 'copying .*/os/root' "$log" && s=1
	grep -q 'sysos/root' "$log" && s=2
	grep -q 'appos/root' "$log" && s=3
	grep -q '^linked ' "$log" && s=4
	grep -qiE 'tweak|patched|wrote ' "$log" && [ $s -ge 4 ] && s=5
	grep -qE '^\*\* ' "$log" && s=6
	[ -e research/ios16-root.simg ] && s=7
	grep -q '^done:' "$log" && s=8
	w=40; f=$(( s * w / 8 ))
	bar=$(printf '%*s' "$f" '' | tr ' ' '#')$(printf '%*s' $((w - f)) '' | tr ' ' '-')
	used=$(df -B1M --output=used /dev/loop0 2>/dev/null | tail -1 | tr -d ' ')
	extra=""
	[ -n "$used" ] && [ $s -lt 7 ] && extra="  image: ${used} MiB"
	[ $s -eq 7 ] && extra="  simg: $(( $(stat -c %s research/ios16-root.simg) / 1048576 )) MiB"
	printf '\r[%s] %3d%%  step %d/8: %-20s%s   ' "$bar" $(( s * 100 / 8 )) "$s" "${names[$s]}" "$extra"
	[ $s -eq 8 ] && { echo; tail -3 "$log"; break; }
	pgrep -f garnet-build-root.sh >/dev/null || { echo; echo "build stopped: see $log"; tail -5 "$log"; break; }
	sleep 2
done
