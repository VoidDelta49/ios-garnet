# ARCHIVED - garnet recovery 2026-12-05 (was RECOVERY-NOW.md; done, phone on stock HyperOS OS3.0.304.0.WNRMIXM)

Historical record only - the "must stay in fastboot" instructions below no longer apply. All steps completed: partition:4, partition:1, partition:2 (each OKAY), flash_all.sh (11m32s, all OKAY,
set_active a, reboot); the user confirmed the phone is back on. The rest of this file is the record.

# (history) garnet recovery - finish this FIRST (state at 2026-12-05 ~11:10)

**The phone is in fastboot and MUST STAY THERE. Do not reboot it, do not unplug it, do not hold any
buttons** until step 4 below has finished. Its firmware disk (LUN 4: bootloader, TrustZone, modem, boot
images...) was just erased, so the only copy of the bootloader is the one running in RAM right now. A
reboot or power loss before step 4 completes means the phone can only be revived through EDL at a
Xiaomi service center.

## What happened (short)
- The dual-boot test (`reboot-ios` / `slotswitch`) flipped only the A/B slot bits. Qualcomm's bootloader
  also swaps every `_a`/`_b` partition's type GUID on a slot change; its fallback then swapped them the
  wrong way, so `ValidateSlotGuids` refused every boot ("Device Error"). Details: NOTES.md, "DUAL BOOT".
- Fix chosen by the user (data loss accepted): reset the partition tables with Xiaomi's stock ones and
  reflash the official **global** fastboot ROM (verified: CRCs, anti-rollback 1, tables match the phone).

## Done
1. `fastboot flash partition:4 .../images/gpt_both4.bin` -> `Writing 'partition:4' OKAY` (LUN 4 erased,
   stock table written, slot A gets its real GUIDs).

## Still to do - run these from this folder, one at a time, phone plugged straight into the laptop
```bash
ROM=/home/mja/Downloads/iosgarnet/garnet_global_images_OS3.0.304.0.WNRMIXM_16.0
fastboot devices                                    # must list the phone as "fastboot"
fastboot flash partition:1 $ROM/images/gpt_both1.bin   # step 2: XBL disk A table (erases LUN 1)
fastboot flash partition:2 $ROM/images/gpt_both2.bin   # step 3: XBL disk B table (erases LUN 2)
cd $ROM && bash ./flash_all.sh                      # step 4: all firmware + HyperOS, ~10-15 min, then reboots
```
- Each `fastboot flash partition:N` must end with `OKAY`. If one fails, run it again; do NOT reboot.
- `flash_all.sh` must reach `Finished`/reboot without an `error` line. If it stops with an error, run it
  again (it is safe to repeat); do NOT reboot in between.
- Use `flash_all.sh` only. **Never `flash_all_lock.sh`** (it relocks the bootloader).
- HyperOS's first boot then takes several minutes. All data is gone; IMEI/calibration (LUN 5: persist,
  modemst1/2, fsg, fsc) are not touched; backups of them are in backup/full-20261205-092503/.

## If something goes wrong
- Phone still in fastboot after an error: just retry the failed command.
- Phone rebooted before step 4 finished, or shows nothing: service center (EDL). Bring
  backup/gpt-restore-20261205/ (partition tables, README with sectors) and backup/full-20261205-092503/.
- Known side effect: 21 small LUN 4 data partitions (secdata, tzsc, connsec, uefivarstore, limits, mdtp,
  bk41-43, ...) are now blank; the firmware should recreate them like on a new phone.

## After the phone works
- Delete this file's urgency: update NOTES.md with the result (it has the full history).
- The iOS work (touch working, patches up to 1014, everyday image shim/out/shim-boot-garnet-touch.img)
  is all committed. Dual boot via `reboot-ios` is disabled for good; any future slot switch must go
  through `fastboot set_active` or Android's bootctl, never the attribute bits alone.
- Disk 0 still has the `iosroot` partition carved (userdata is 64 GiB smaller); fine to leave.
