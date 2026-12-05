# ios-garnet: iOS 16 on the Redmi Note 13 Pro 5G, with dual boot

A port of [ios-sweet](https://github.com/dipa-studio/ios-sweet) to the Xiaomi
**Redmi Note 13 Pro 5G / POCO X6 5G** (`garnet`, Qualcomm **SM7435 Snapdragon
7s Gen 2**). It starts from the
[POCO M8 5G port](https://github.com/mkukarin01/ios-topaz-experiments/tree/kunzite)
(`kunzite`, SM6475 Snapdragon 6 Gen 3), whose chip is reported to be a
down-clocked 7s Gen 2 from the same "parrot" family: same Cortex-A78/A55
cores, Adreno 710 GPU, GICv3 and UFS IP.

What this branch adds on top of kunzite:

1. **Board profiles** (`boards/*.json`). Every phone-specific address comes
   from a profile generated from the phone's own live device tree
   (`tools/fdtinfo.py`), not from constants scattered through the code.
2. **Dual boot with a one-shot slot switch** (`dualboot/`). Android stays as it
   is; iOS gets its own **64 GiB GPT partition** and the phone's spare A/B boot
   slot. "Reboot to iOS" is a button in Magisk/KernelSU, and *any* reboot of iOS
   lands back in Android, with no PC or button combos needed.
3. **Removal in one command**, which gives the 64 GiB back to Android without
   wiping it.

> **Status: untested on hardware.** Nobody has booted this on a garnet yet. The
> dual-boot tools are tested offline (below); the shim builds; the kernel is
> kunzite's. Expect the first boots to be bring-up work, the same as every port
> listed on hackiosx.dev. This is an experiment, not a usable phone OS: no
> cellular, no Bluetooth, no camera, and Apple's security model is switched off.

## How the dual boot works

> **WARNING (2026-12-05): `reboot-ios` / `slotswitch ios-once` is DISABLED.** Tested on a real garnet it
> soft-bricked the phone into fastboot. Qualcomm's ABL does not just read the boot_a/boot_b attribute
> bits: a slot switch also swaps the partition type GUIDs of every `_a`/`_b` pair and the UFS boot LUN,
> and `ValidateSlotGuids()` refuses to boot otherwise ("Device Error"). The model below is wrong. Use
> `fastboot set_active` (or Android's bootctl HAL) for slot switches; never edit the attributes alone.

```
                  Android (slot A, untouched)          iOS
 boot partition   boot_a: Android kernel               boot_b: the shim + XNU payload
 firmware         *_a                                  *_b  = copy of *_a ("copy-slot")
 storage          userdata (f2fs, now 64 GiB smaller)  iosroot: 64 GiB HFS+ (new GPT partition)
```

Qualcomm's bootloader (ABL) stores the A/B state in GPT attribute bits of
`boot_a`/`boot_b`: *active*, *retry count*, *successful*. When it starts an
active slot that isn't marked successful, it uses up one retry; with none left,
it marks that slot unbootable and falls back to the other one.

`reboot-ios` makes slot B active with **one** retry and leaves A marked
successful:

```
reboot-ios  -> boot 1: ABL spends B's only retry, starts the shim -> iOS
            -> any reboot: B has no retries left -> ABL falls back to A -> Android
```

iOS never marks its slot successful, so each switch is good for exactly one
boot (`reboot-ios 3` gives three). Android is always whichever slot is active.
After an OTA puts Android on slot B, the shim goes into A instead; every tool
works this out for itself.

## Install

You need: a garnet with an **unlocked bootloader**, rooted Android
(Magisk/KernelSU, with Shell allowed root), a Linux PC with `adb`, `fastboot`,
`python3`, `clang`/`ld.lld` and `img2simg`, and a GitHub account for the kernel
build. Use a phone whose data you can afford to lose.

```bash
dualboot/garnet-dualboot.sh check     # read-only: device, slot, partition table
dualboot/garnet-dualboot.sh backup    # GPTs + persist/modemst/boot images -> backup/
dualboot/garnet-dualboot.sh dump      # live FDT -> dtb/, draft board profile
```

Review `dtb/garnet-report.json`. Anything the tree couldn't settle is printed
as a TODO. Then `cp dtb/garnet-board.json boards/garnet.json`. The profile that
ships in the repo is a **provisional** one (kunzite's addresses plus garnet's
1220×2712 panel) and is marked `"verified": false`.

**Carve the 64 GiB partition.** This is the one step that erases Android: f2fs
can't shrink, so `userdata` is formatted after the GPT change. The script
shows the new table, asks you to type `WIPE ANDROID`, saves the old GPT,
writes and reads back both GPT copies, then runs `fastboot -w`.

```bash
dualboot/garnet-dualboot.sh carve 64G
```

Set Android up again and re-root it. Then:

```bash
dualboot/garnet-dualboot.sh copy-slot                          # slot A firmware -> slot B (typed COPY)
BOARD=garnet shim/build.sh shim/out/payload.bin                # see "Building iOS" below
dualboot/garnet-dualboot.sh flash-shim shim/out/shim-boot.img  # -> boot of the non-Android slot
dualboot/garnet-dualboot.sh flash-root ios16-root.simg         # -> iosroot
dualboot/garnet-dualboot.sh module                             # Magisk/KernelSU module zip -> phone
```

Install the module, reboot, and use its **Action** button, or run
`adb shell su -c reboot-ios`. To come back, reboot iOS: hold Power, or use
Settings if it gets that far. `reboot-ios --status` shows the slots and
`reboot-ios --cancel` undoes a pending switch.

The first time, watch the switch happen. The ABL behaviour above is Qualcomm's
published logic, and the tests check against a model of it, not against
Xiaomi's binary. If the phone ever ends up somewhere unexpected, Power + Volume
down always reaches fastboot, where `fastboot set_active a` puts Android back.

## Remove

```bash
dualboot/garnet-dualboot.sh remove            # keeps Android's data
dualboot/garnet-dualboot.sh remove --format   # also formats so f2fs uses the space now
```

Removal (typed `REMOVE IOS`) cancels any pending switch, copies Android's
`boot` over the shim, deletes `iosroot` and grows `userdata` back to its old
end. Android's f2fs keeps its current size until the next format; `--format`
does that now. The GPT from before every change is in `backup/gpt-*`, and
`garnet-dualboot.sh restore-gpt backup/gpt-…` puts it back.

## Building iOS

Same steps as the kunzite README, with garnet's board profile and partition:

```bash
gh workflow run xnu.yml -R YOU/ios-garnet --ref garnet              # kernel, GitHub macOS runner
sudo bash tools/mkiosroot.sh OS.dmg SystemOS.dmg AppOS.dmg ios16-root.img 65520M
#   65520M = 64 GiB - 16 MiB: the kernel keeps its log ring in the last 4 MiB of iosroot
python3 tools/mkadt.py shim/out/garnet.adt --board boards/garnet.json
python3 tools/mkpayload.py xnu/out/kernel.development.sweet shim/out/garnet.adt shim/out/payload.bin \
    --cmdline '... rd=ufsroot0 ufsroot=iosroot ufsrw=1 rootrw=1 ...'
BOARD=garnet shim/build.sh shim/out/payload.bin
```

`ufsroot=iosroot` points the kernel's UFS root driver (patch 0028) at the new
partition; without it the kernel would go for `userdata`. The shim's log viewer
and `tools/sweet-log-pull.sh` read the log from `iosroot` too. Because you're
back in Android after every iOS session, the log can be pulled from rooted
Android with no recovery needed.

## What still has to happen on the phone

In bring-up order (see `site/porting.html` in ios-sweet for the method):

| Step | What to check | Where |
| --- | --- | --- |
| 1 | ABL starts the shim from `boot_b` (boot v4, payload appended to the kernel like kunzite) | `shim/build.sh` |
| 2 | Picture: framebuffer at the profile's `fb_base`, 1220×2712; the panel might be command-mode (needs a refresh poke) | `fdtinfo` report `panels[].mode` |
| 3 | RAM window, GIC, timer INTID 27, UFS host at the same address as kunzite? | `boards/garnet.json` vs. live FDT |
| 4 | Root found: is `userdata` (so `iosroot`) on LUN 0? `check` warns if not; the driver only reads LUN 0 | patch 0028 |
| 5 | Panel size in the kernel: these patches hard-code 1080×2400 and need garnet values or ADT-driven sizes | 0010, 0046, 0061, 0114, 0142 |
| 6 | Touch: kunzite drives a Goodix GT9916K over SPI. Check garnet's chip, bus, pins and rail in the report | 0967 (and 0060/0062) |
| 7 | Keys: PMIC over SPMI, likely the same PMIC family | 0966 |

## Tests (offline, no phone)

```bash
dualboot/test.sh          # GPT carve/remove on a 238 GiB 4K-sector image, slotswitch + ABL model
dualboot/test-script.sh   # garnet-dualboot.sh end to end against mock adb/fastboot
tools/test-fdtinfo.sh     # board profile from a synthetic parrot device tree
```

What these tests don't prove: that Xiaomi's ABL behaves like the model, and
that the static aarch64 `slotswitch` runs on Android (it's the same source as
the host build the tests run, built freestanding with no libc).

## Credits

ios-sweet (dipa-studio), the Redmi Note 12 / POCO M8 ports (MakrSas,
mkukarin01), HackiOS (OOSEX GANG). See `CREDITS.md`. iOS is Apple's software:
nothing from Apple is in this repository, and the root image is built from the
IPSW you download yourself.
