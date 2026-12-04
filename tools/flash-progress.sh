#!/bin/bash
# Progress bar for a sparse fastboot flash, read from its log ("Sending sparse 'X' N/M").
#   tools/flash-progress.sh LOG
log=${1:?usage: flash-progress.sh LOG}
while :; do
	txt=$(tr '\r' '\n' < "$log" 2>/dev/null)
	last=$(grep -oE "sparse '[^']+' [0-9]+/[0-9]+" <<<"$txt" | tail -1)
	n=0 m=1
	[[ $last =~ ([0-9]+)/([0-9]+) ]] && n=${BASH_REMATCH[1]} m=${BASH_REMATCH[2]}
	ok=$(grep -cE "^Writing '.*OKAY" <<<"$txt")
	pct=$(( ok * 100 / m ))
	w=40; f=$(( ok * w / m ))
	bar=$(printf '%*s' "$f" '' | tr ' ' '#')$(printf '%*s' $((w - f)) '' | tr ' ' '-')
	printf '\r[%s] %3d%%  chunk %d/%d written   ' "$bar" "$pct" "$ok" "$m"
	if grep -q '^exit=' <<<"$txt"; then
		echo; grep -E 'exit=|FAILED|Finished|done\.' <<<"$txt" | sed 's/\x1b\[[0-9;]*m//g'
		break
	fi
	sleep 2
done
