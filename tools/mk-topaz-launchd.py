#!/usr/bin/env python3
"""launchd.plist for the GPU userland: the phone's job cache with backboardd behind the wrapper.

  mk-topaz-launchd.py IN.plist OUT.plist [--no-agent]

IN = /System/Library/xpc/launchd.plist as it is on the phone (research/ios16-root.img mounted
read-only holds the same file, today's capture-service renames included). Changes, nothing else:
  - com.apple.backboardd: ProgramArguments [/topaz/bin/backboardd] (glue plan 3.6 way 2: the wrapper
    adds /topaz/lib/libtopaz-inject.dylib to DYLD_INSERT_LIBRARIES and execs the untouched
    /usr/libexec/backboardd, after waiting up to 90 s for RedwoodGPU; gl=0 or no GPU = the CPU)
  - unless --no-agent: com.kunzite.agent (/topaz/bin/kunzite-agent, TCP 8022 on the USB network,
    root, KeepAlive), as tools/root-add-agent-mac.sh added it on kunzite
Written as a binary plist, as launchd's cache is. Rollback: the installer keeps the old file as
launchd.plist.pre-topaz.
"""
import plistlib, sys

BBD_LABEL = 'com.apple.backboardd'
WRAPPER = '/topaz/bin/backboardd'
AGENT_KEY = '/System/Library/LaunchDaemons/com.kunzite.agent.plist'
AGENT = {
    'Label': 'com.kunzite.agent',
    'Program': '/topaz/bin/kunzite-agent',
    'RunAtLoad': True,
    'KeepAlive': True,
    'LimitLoadToSessionType': 'System',
    'ThrottleInterval': 2,
    'StandardOutPath': '/dev/console',
    'StandardErrorPath': '/dev/console',
}


def main():
    args = [a for a in sys.argv[1:] if not a.startswith('--')]
    if len(args) != 2:
        sys.exit(__doc__)
    p = plistlib.load(open(args[0], 'rb'))
    ld = p['LaunchDaemons']
    bbd = [k for k, v in ld.items() if v.get('Label') == BBD_LABEL]
    if len(bbd) != 1:
        sys.exit(f'{len(bbd)} {BBD_LABEL} jobs')
    job = ld[bbd[0]]
    old = job.get('ProgramArguments')
    if old != ['/usr/libexec/backboardd'] and old != [WRAPPER]:
        sys.exit(f'unexpected {BBD_LABEL} ProgramArguments {old}')
    job['ProgramArguments'] = [WRAPPER]
    if '--no-agent' not in sys.argv:
        if any(v.get('Label') == AGENT['Label'] for k, v in ld.items() if k != AGENT_KEY):
            sys.exit('an agent job exists under another key')
        ld[AGENT_KEY] = dict(AGENT)
    with open(args[1], 'wb') as f:
        plistlib.dump(p, f, fmt=plistlib.FMT_BINARY)
    # what changed, checked by reading both back
    a, b = plistlib.load(open(args[0], 'rb')), plistlib.load(open(args[1], 'rb'))
    diff = [k for k in set(a['LaunchDaemons']) | set(b['LaunchDaemons'])
            if a['LaunchDaemons'].get(k) != b['LaunchDaemons'].get(k)]
    others = {k for k in set(a) | set(b) if k != 'LaunchDaemons' and a.get(k) != b.get(k)}
    print(f'{args[1]}: {len(b["LaunchDaemons"])} daemons ({len(a["LaunchDaemons"])} before); changed: '
          f'{sorted(diff)}; other top-level keys changed: {sorted(others) or "none"}', file=sys.stderr)


if __name__ == '__main__':
    main()
