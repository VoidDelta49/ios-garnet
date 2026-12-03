#!/bin/bash
# tools/fdtinfo.py against tools/testdata/parrot-like.dts (synthetic, needs dtc)
set -euo pipefail
cd "$(dirname "$0")"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
dtc -q -I dts -O dtb -o "$T/p.dtb" testdata/parrot-like.dts
python3 fdtinfo.py "$T/p.dtb" --json "$T/b.json" > "$T/r.json" 2>/dev/null
python3 - "$T/b.json" "$T/r.json" <<'PY'
import json, sys
b, r = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
want = {'phys_base': '0x8a0000000', 'mem_size': '0xe0000000', 'gicd': '0x17200000', 'gicr': '0x17260000',
        'fb_base': '0xb8000000', 'fb_w': 1220, 'fb_h': 2712, 'ufs': '0x1d84000', 'root_partition': 'iosroot'}
bad = {k: (b.get(k), v) for k, v in want.items() if b.get(k) != v}
assert not bad, bad
assert r['touch'][0]['compatible'] == ['goodix,gt9916'] and r['panels'][0]['mode'] == 'video', r
assert r['vtimer_intid_dt'] == 27
print('PASS: fdtinfo board profile and report (%d fields)' % len(want))
PY
