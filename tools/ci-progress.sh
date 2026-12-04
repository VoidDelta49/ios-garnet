#!/bin/bash
# Progress bar for a GitHub Actions run (xnu.yml): steps done, the current step, elapsed time.
# The Build step dominates; its share of the bar is time-based against EST minutes (default 60).
#   tools/ci-progress.sh RUN_ID [REPO] [EST]
run=${1:?usage: ci-progress.sh RUN_ID [REPO] [EST_MIN]}
repo=${2:-VoidDelta49/ios-garnet}
est=${3:-60}
while :; do
	j=$(gh run view "$run" -R "$repo" --json status,conclusion,jobs 2>/dev/null) || { sleep 30; continue; }
	st=$(jq -r .status <<<"$j")
	read -r total done_n cur start <<<"$(jq -r '.jobs[0] as $x | [($x.steps|length), ([$x.steps[]|select(.status=="completed")]|length), (([$x.steps[]|select(.status=="in_progress")|.name][0] // "-")|gsub(" ";"_")), ($x.startedAt // "")] | @tsv' <<<"$j")"
	now=$(date +%s); t0=$(date -d "$start" +%s 2>/dev/null || echo "$now")
	el=$(( (now - t0) / 60 ))
	# Build = 80 % of the bar, time-based; the other steps share the rest.
	bstart=$(jq -r '.jobs[0].steps[]|select(.name=="Build")|.startedAt // empty' <<<"$j")
	bstat=$(jq -r '.jobs[0].steps[]|select(.name=="Build")|.status' <<<"$j")
	if [ "$bstat" = completed ]; then bp=80
	elif [ -n "$bstart" ] && [ "$bstat" = in_progress ]; then
		bm=$(( (now - $(date -d "$bstart" +%s)) / 60 )); bp=$(( bm * 80 / est )); [ $bp -gt 79 ] && bp=79
	else bp=0; fi
	pct=$(( bp + (done_n * 20 / (total > 0 ? total : 1)) )); [ $pct -gt 100 ] && pct=100
	[ "$st" = completed ] && pct=100
	w=40; f=$(( pct * w / 100 ))
	bar=$(printf '%*s' "$f" '' | tr ' ' '#')$(printf '%*s' $((w - f)) '' | tr ' ' '-')
	printf '\r[%s] %3d%%  step %d/%d %-28s %3d min   ' "$bar" "$pct" "$done_n" "$total" "${cur//_/ }" "$el"
	if [ "$st" = completed ]; then
		echo; echo "run $run: $(jq -r .conclusion <<<"$j")"; break
	fi
	sleep 30
done
