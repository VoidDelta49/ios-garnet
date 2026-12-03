#!/usr/bin/env python3
"""Model of Qualcomm ABL's A/B slot choice (edk2 LinuxLoader FindBootableSlot),
used by test.sh to check what slotswitch's attribute words lead to. It is a
model of the published Qualcomm logic, not Xiaomi's binary: the real check is
on the phone (README: "First switch: watch it once").

    abl_model.py DISK  -> prints the slot the next boot starts, updates the GPT like ABL
"""
import sys
sys.path.insert(0, __import__('os').path.dirname(__file__))
import gpt

ACTIVE, SUCCESS, UNBOOT = 1 << 50, 1 << 54, 1 << 55
RETRY_SHIFT, RETRY = 51, 7 << 51


def boot(path):
    g = gpt.GPT(path)
    slots = {s: g.find('boot_' + s) for s in 'ab'}
    act = [s for s, e in slots.items() if e.attr & ACTIVE]
    if len(act) != 1:
        raise SystemExit(f'{len(act)} active slots')
    cur = act[0]
    for _ in range(2):
        e = slots[cur]
        tries = (e.attr & RETRY) >> RETRY_SHIFT
        if not e.attr & UNBOOT and e.attr & SUCCESS:
            break
        if not e.attr & UNBOOT and tries > 0:
            e.attr = (e.attr & ~RETRY) | ((tries - 1) << RETRY_SHIFT)
            break
        # no tries left: unbootable, switch to the other slot
        e.attr = (e.attr | UNBOOT) & ~ACTIVE
        cur = 'b' if cur == 'a' else 'a'
        slots[cur].attr |= ACTIVE
    else:
        raise SystemExit('no bootable slot (phone would sit in fastboot)')
    g.write()
    return cur


if __name__ == '__main__':
    print(boot(sys.argv[1]))
