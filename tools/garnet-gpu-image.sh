#!/bin/bash
# mk-probe.sh RUN N NAME "extra boot-args": CI kernel -> xnu/out-gN, payload with the GPU-firmware ADT,
# shim -> shim/out/shim-boot-NAME.img (boots iOS directly). Base cmdline = g18d's (boot_a everyday).
set -eu
R=$1; N=$2; NAME=$3; EXTRA=$4
cd /home/mja/Downloads/iosgarnet/ios-garnet
if [ ! -f "xnu/out-g$N/kernel.development.sweet" ]; then
	rm -rf "xnu/out-g$N"
	gh run download "$R" -R VoidDelta49/ios-garnet -n xnu-kernel -D "xnu/out-g$N"
fi
(cd "xnu/out-g$N" && sha256sum -c --quiet SHA256SUMS) && echo "kernel g$N sha OK"
for s in "from the ADT" "kgpu_db" "built-in parrot tables" ${NEED:-}; do
	strings "xnu/out-g$N/kernel.development.sweet" | grep -qF "$s" || { echo "kernel lacks: $s"; exit 4; }
done
BASE=$(strings shim/out/payload-g18d.bin | grep -m1 'rd=ufsroot0' | sed "${SUB:-}")
CMD="$BASE $EXTRA"
echo "cmdline: $CMD"
python3 tools/mkpayload.py "xnu/out-g$N/kernel.development.sweet" "${ADT:-shim/out/garnet-ios-gpufw.adt}" \
	"shim/out/payload-$NAME.bin" --cmdline "$CMD" >/dev/null
(cd shim && ./build.sh "../shim/out/payload-$NAME.bin" >/dev/null 2>&1 && cp out/shim-boot.img "out/shim-boot-$NAME.img")
sha256sum "shim/out/shim-boot-$NAME.img"
strings "shim/out/shim-boot-$NAME.img" | grep -c "gmu_gen70000.bin"
