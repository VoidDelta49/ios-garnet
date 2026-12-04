# garnet: wipe day runbook

The one session that gives iOS its own partition. It **erases Android's data** once
(f2fs can't shrink). Everything before it can be done without the phone being wiped;
everything after it keeps both systems.

Budget: about 2-3 hours with the phone, most of it Android setup and the 10-minute
root flash. Do the "before" part the day before.

## Before (no phone needed, or phone in normal use)

1. **Back up Android** the usual way: Google/photos sync, WhatsApp/Signal chat backups,
   2FA app export (Aegis/Authenticator transfer), anything in internal storage
   (`adb pull /sdcard/ ~/garnet-sdcard/`). Assume everything not backed up is gone.
2. **Kernel**: a CI build with patches 1002 (canvas) and 1003 (touch, optional).
   Needs a GitHub fork to push `garnet` to.
3. **Root image** (PC, needs `sudo`, ~146 GB free here is enough):
   - IPSW: iPhone X iOS 16.7.16 **20H392** (the build kunzite's userland matches),
     5.75 GiB, `iPhone10,3,iPhone10,6_16.7.16_20H392_Restore.ipsw` from updates.cdn-apple.com.
   - Tools: `apfs-fuse`, `hfsprogs` (AUR), `img2simg` (installed).
   - `sudo bash tools/mkiosroot.sh OS.dmg SystemOS.dmg AppOS.dmg ios16-root.img 65520M`
     (64 GiB - 16 MiB: the kernel's log ring lives in the last 4 MiB of iosroot), then
     `sudo tools/sweet-root-tweaks.py MOUNTED_ROOT`, then `img2simg` -> `ios16-root.simg`.
   - `research/ipsw-x/d22ap.adt` for mkadt's /product node (`tools/remotezip.py` fetches
     only that file from the IPSW).
4. **Boot image**: `python3 tools/mkadt.py shim/out/garnet.adt --board boards/garnet.json`,
   `mkpayload.py KERNEL shim/out/garnet.adt shim/out/payload.bin --cmdline "<below>"`,
   `cd shim && ./build.sh ../shim/out/payload.bin`.
   First full-iOS cmdline (kunzite's standard set, with garnet's partition and touch):

   ```
   debug=0xc serial=3 cpus=8 keepsyms=1 -noprogress rd=ufsroot0 ufsroot=iosroot
   unentitled_ios_sim_launch=1 ignition_level=1 wdt_test=no_user_checkin ufsrw=1 rootrw=1
   launchd_unsecure_cache=1 wdt=-1 sweetfb_noconsole=1 sweetfb_hz=30 sweetfb_stayon=1
   ufslogsecs=1 sweettouch=2
   ```

   `sweetfb_stayon=1` is a must (display-off resets the SoC on parrot). Use `sweettouch=0`
   instead if 1003 is not in the kernel.

## With the phone

Rehearsed offline on 2026-12-04 against this phone's own LUN 0 table
(`backup/full-20261203-210916/sda-*.bin`): carve gives userdata 398.26 GiB +
iosroot 64.00 GiB at LBA 107611904..124389370; remove restores both GPT copies
byte for byte.

| # | Command | What it does | Time |
| --- | --- | --- | --- |
| 1 | `dualboot/garnet-dualboot.sh check` | read-only: slots, table, root | 1 min |
| 2 | `dualboot/garnet-dualboot.sh backup` | fresh GPTs + boot/vbmeta/persist images | 5 min |
| 3 | `dualboot/garnet-dualboot.sh carve 64G` | type `WIPE ANDROID`; GPT write + verify, `fastboot -w` | 2 min |
| 4 | `fastboot reboot` | Android first-boot setup, restore backups, re-root (KernelSU) | 30-60 min |
| 5 | `dualboot/garnet-dualboot.sh copy-slot` | type `COPY`; Android's slot firmware -> the other slot | 5 min |
| 6 | `dualboot/garnet-dualboot.sh flash-shim shim/out/shim-boot.img` | shim -> boot of the non-Android slot (today: boot_a) | 1 min |
| 7 | `dualboot/garnet-dualboot.sh flash-root ios16-root.simg` | iOS root -> iosroot | ~10 min |
| 8 | `dualboot/garnet-dualboot.sh module` | reboot-to-iOS module -> install in KernelSU | 2 min |
| 9 | KernelSU module **Action** (or `adb shell su -c reboot-ios`) | one-shot boot into iOS; any reboot comes back to Android | - |

First iOS boot: try it with `fastboot boot shim/out/shim-boot.img` before step 9 (RAM only,
same result, no slot switch). If ABL hangs on the first `fastboot boot` after the big flash
(kunzite did), Power + Volume down and retry.

## If something goes wrong

- Phone in Xiaomi **crashdump** mode: hold Power 15-20 s.
- Anything unexpected at boot: Power + Volume down -> fastboot, `fastboot set_active <android slot>`
  (today `b`), `fastboot reboot`.
- Bad partition table: `dualboot/garnet-dualboot.sh restore-gpt backup/gpt-before-carve-*`.
- Undo everything: `dualboot/garnet-dualboot.sh remove` (gives the 64 GiB back; `--format` to
  let Android use it immediately, which wipes Android once more).

After any Android OTA / OrangeFox flash: `copy-slot` and `flash-shim` again (the update lands in
the shim's slot). Never run a stock Xiaomi `flash_all` that contains a GPT: it deletes iosroot.
