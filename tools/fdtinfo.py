#!/usr/bin/env python3
"""Read a phone's live flattened device tree and write a board profile.

    fdtinfo.py LIVE.dtb                       # human-readable report
    fdtinfo.py LIVE.dtb --json boards/X.json  # also write the board profile

Get LIVE.dtb from a running phone or recovery (root):
    adb shell su -c 'cat /sys/firmware/fdt' > dtb/live.dtb      (Android, root)
    adb pull /sys/firmware/fdt dtb/live.dtb                       (recovery)
(`tools/garnet-dump.sh` does this and more.)

Everything the shim and tools/mkadt.py need is derived here: the RAM window
XNU may use (the biggest stretch with no reserved-memory carve-out in it),
the GICv3, UFS host, splash framebuffer + panel size, timer interrupt, CPU
MPIDRs, and - for the driver work - the touch, key and panel nodes. Values
the tree cannot answer are left null and reported as TODO; nothing is
guessed silently. No third-party Python modules needed.
"""
import json, struct, sys

FDT_MAGIC = 0xd00dfeed
BEGIN, END, PROP, NOP, FEND = 1, 2, 3, 4, 9


class Node:
    def __init__(self, name, parent=None):
        self.name, self.parent, self.props, self.children = name, parent, {}, []

    @property
    def path(self):
        if self.parent is None:
            return '/'
        p = self.parent.path
        return (p if p != '/' else '') + '/' + self.name

    def walk(self):
        yield self
        for c in self.children:
            yield from c.walk()

    def cells(self, key):
        v = self.props.get(key)
        return list(struct.unpack('>%dI' % (len(v) // 4), v)) if v else []

    def strs(self, key):
        v = self.props.get(key)
        return [s.decode(errors='replace') for s in v.split(b'\0') if s] if v else []

    def compat(self):
        return self.strs('compatible')

    def addr_cells(self):
        n = self
        c = n.parent.cells('#address-cells') if n.parent else []
        return c[0] if c else 2

    def size_cells(self):
        c = self.parent.cells('#size-cells') if self.parent else []
        return c[0] if c else 1

    def regs(self):
        """[(addr, size), ...] using the parent's cell counts."""
        cells, ac, sc = self.cells('reg'), self.addr_cells(), self.size_cells()
        out, step = [], ac + sc
        for i in range(0, len(cells) - step + 1, step):
            a = 0
            for c in cells[i:i + ac]:
                a = (a << 32) | c
            s = 0
            for c in cells[i + ac:i + step]:
                s = (s << 32) | c
            out.append((a, s))
        return out


def parse(blob):
    magic, total, off_struct, off_strings = struct.unpack_from('>4I', blob, 0)
    if magic != FDT_MAGIC:
        raise SystemExit('not a flattened device tree (bad magic)')
    def string(o):
        e = blob.index(b'\0', off_strings + o)
        return blob[off_strings + o:e].decode()
    p, root, cur = off_struct, None, None
    while True:
        tok, = struct.unpack_from('>I', blob, p); p += 4
        if tok == BEGIN:
            e = blob.index(b'\0', p)
            name = blob[p:e].decode(errors='replace')
            p = (e + 4) & ~3
            n = Node(name, cur)
            if cur is None:
                root = n
            else:
                cur.children.append(n)
            cur = n
        elif tok == END:
            cur = cur.parent
        elif tok == PROP:
            ln, no = struct.unpack_from('>2I', blob, p); p += 8
            cur.props[string(no)] = blob[p:p + ln]
            p = (p + ln + 3) & ~3
        elif tok == NOP:
            continue
        elif tok == FEND:
            return root
        else:
            raise SystemExit(f'bad FDT token {tok:#x} at {p - 4:#x}')


def find(root, pred):
    return [n for n in root.walk() if pred(n)]


def by_compat(root, *needles):
    return find(root, lambda n: any(any(k in c for k in needles) for c in n.compat()))


def okay(n):
    s = n.props.get('status')
    return s is None or s.rstrip(b'\0') in (b'okay', b'ok')


def free_windows(banks, reserved, align=0x200000):
    """RAM ranges not covered by any reserved region, largest first."""
    out = []
    for base, size in banks:
        segs = [(base, base + size)]
        for rb, rs in reserved:
            nxt = []
            for a, b in segs:
                if rb + rs <= a or rb >= b:
                    nxt.append((a, b))
                    continue
                if rb > a:
                    nxt.append((a, rb))
                if rb + rs < b:
                    nxt.append((rb + rs, b))
            segs = nxt
        for a, b in segs:
            a2, b2 = (a + align - 1) & ~(align - 1), b & ~(align - 1)
            if b2 > a2:
                out.append((a2, b2 - a2))
    return sorted(out, key=lambda r: -r[1])


def report(root):
    todo, info = [], {}
    h = lambda v: None if v is None else hex(v)

    # --- memory and carve-outs
    banks = []
    for n in find(root, lambda n: n.parent is root and n.name.split('@')[0] == 'memory'):
        banks += n.regs()
    rmem = find(root, lambda n: n.parent is not None and n.parent.name == 'reserved-memory')
    reserved = [(a, s) for n in rmem for a, s in n.regs() if s]
    win = free_windows(banks, reserved)
    info['memory_banks'] = [[h(a), h(s)] for a, s in banks]
    info['reserved_regions'] = len(reserved)
    if win:
        info['phys_base'], info['mem_size'] = h(win[0][0]), h(win[0][1])
    else:
        todo.append('no free RAM window found (check /memory and /reserved-memory by hand)')
    low = [w for w in win if w[0] + w[1] <= 0x100000000]
    if low:
        info['low_phys_base'], info['low_mem_size'] = h(low[0][0]), h(low[0][1])

    # --- framebuffer left lit by ABL
    splash = [n for n in rmem if 'splash' in n.name or 'display' in n.name.lower() and 'cont' in n.name]
    if splash and splash[0].regs():
        info['fb_base'], info['fb_size'] = h(splash[0].regs()[0][0]), h(splash[0].regs()[0][1])
        info['fb_node'] = splash[0].path
    else:
        todo.append('no cont_splash reserved-memory node: find the framebuffer by hand')

    # --- panel size (Qualcomm downstream panel nodes)
    panels = find(root, lambda n: 'qcom,mdss-dsi-panel-width' in n.props or 'qcom,mdss-dsi-panel-name' in n.props)
    pinfo = []
    for p in panels:
        w = p.cells('qcom,mdss-dsi-panel-width')
        hh = p.cells('qcom,mdss-dsi-panel-height')
        # newer trees keep width/height inside display-timings children
        for c in p.walk():
            w = w or c.cells('qcom,mdss-dsi-panel-width')
            hh = hh or c.cells('qcom,mdss-dsi-panel-height')
        pinfo.append({'node': p.path, 'name': (p.strs('qcom,mdss-dsi-panel-name') or [''])[0],
                      'width': w[0] if w else None, 'height': hh[0] if hh else None,
                      'mode': ('command' if b'cmd' in p.props.get('qcom,mdss-dsi-panel-type', b'') else
                               'video' if b'video' in p.props.get('qcom,mdss-dsi-panel-type', b'') else 'unknown')})
    info['panels'] = pinfo
    sizes = {(p['width'], p['height']) for p in pinfo if p['width']}
    if len(sizes) == 1:
        info['fb_w'], info['fb_h'] = sizes.pop()
    else:
        todo.append('panel size ambiguous or missing: read it off the panel ABL actually lit '
                    '(/proc/cmdline msm_drm.dsi_display0=... names it) and set fb_w/fb_h')

    # --- GICv3
    gic = [n for n in by_compat(root, 'arm,gic-v3') if n.regs()]
    if gic:
        r = gic[0].regs()
        info['gicd'], info['gicd_size'] = h(r[0][0]), h(r[0][1])
        if len(r) > 1:
            info['gicr'], info['gicr_size'] = h(r[1][0]), h(r[1][1])
    else:
        todo.append('no arm,gic-v3 node')

    # --- timer
    t = by_compat(root, 'arm,armv8-timer')
    if t:
        irq = t[0].cells('interrupts')
        # (type, num, flags) x4: secure phys, non-secure phys, virt, hyp
        ppis = [irq[i + 1] + 16 for i in range(0, len(irq) - 2, 3)]
        info['timer_ppis_intid'] = ppis
        info['vtimer_intid_dt'] = ppis[2] if len(ppis) > 2 else None
        todo.append(f'vtimer: this tree says INTID {info["vtimer_intid_dt"]}; on the M8 (same SoC) only '
                    'INTID 27 delivered under the EL2 monitor. The profile uses 27 - confirm with the shim\'s timer test')
    freq = [n.cells('clock-frequency') for n in t] if t else []
    info['timebase'] = (freq[0][0] if freq and freq[0] else 19200000)

    # --- CPUs
    cpus = find(root, lambda n: n.parent is not None and n.parent.name == 'cpus'
                and n.props.get('device_type', b'').startswith(b'cpu'))
    info['cpus'] = [{'mpidr': h(n.cells('reg')[-1]) if n.cells('reg') else None,
                     'compatible': n.compat()[:1],
                     'capacity': (n.cells('capacity-dmips-mhz') or [None])[0]} for n in cpus]

    # --- UFS
    ufs = [n for n in by_compat(root, 'qcom,ufshc') if okay(n) and n.regs()]
    if ufs:
        info['ufs'], info['ufs_size'] = h(ufs[0].regs()[0][0]), h(ufs[0].regs()[0][1])
    else:
        todo.append('no enabled qcom,ufshc node')

    # --- PS_HOLD / reset
    ps = by_compat(root, 'qcom,pshold')
    info['pshold'] = h(ps[0].regs()[0][0]) if ps and ps[0].regs() else None

    # --- driver work: touch, keys, PMIC
    touch_keys = ('goodix', 'focaltech', 'fts', 'novatek', 'nt36', 'synaptics', 'st,fts', 'xiaomi,touch', 'gt9')
    touch = [n for n in by_compat(root, *touch_keys) if okay(n)]
    info['touch'] = [{'node': n.path, 'compatible': n.compat(),
                      'bus': n.parent.path if n.parent else None,
                      'bus_compatible': n.parent.compat() if n.parent else [],
                      'bus_reg': [[h(a), h(s)] for a, s in (n.parent.regs() if n.parent else [])]}
                     for n in touch]
    if not touch:
        todo.append('no touch controller node matched: search the tree for the touch IC by hand')
    keys = by_compat(root, 'qcom,pm8941-pwrkey', 'qcom,pm8941-resin', 'qcom,pmk8350-pon', 'gpio-keys', 'qcom,pon')
    info['keys'] = [{'node': n.path, 'compatible': n.compat()} for n in keys if okay(n)]
    spmi = by_compat(root, 'qcom,spmi-pmic-arb')
    info['spmi'] = [{'node': n.path, 'compatible': n.compat(), 'reg': [[h(a), h(s)] for a, s in n.regs()]} for n in spmi]

    model = root.strs('model')
    info['model'] = model[0] if model else None
    info['compatible'] = root.compat()
    return info, todo


def board_profile(info, name):
    """The subset tools/mkadt.py and the shim consume (see boards/README.md)."""
    keys = ('phys_base', 'mem_size', 'gicd', 'gicd_size', 'gicr', 'gicr_size', 'fb_base', 'fb_size',
            'fb_w', 'fb_h', 'ufs', 'ufs_size', 'timebase')
    b = {'name': name, 'verified': False, 'source': 'tools/fdtinfo.py (live FDT)'}
    for k in keys:
        b[k] = info.get(k)
    b['vtimer_intid'] = 27
    b['cpu_mpidrs'] = [c['mpidr'] for c in info['cpus']]
    b['root_partition'] = 'iosroot'
    return b


def main():
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    root = parse(open(sys.argv[1], 'rb').read())
    info, todo = report(root)
    print(json.dumps(info, indent=2))
    if todo:
        print('\nTODO (the tree did not settle these):', file=sys.stderr)
        for t in todo:
            print('  -', t, file=sys.stderr)
    if '--json' in sys.argv:
        out = sys.argv[sys.argv.index('--json') + 1]
        name = out.rsplit('/', 1)[-1].rsplit('.', 1)[0].removesuffix('-board')
        json.dump(board_profile(info, name), open(out, 'w'), indent=2)
        print(f'\nwrote {out} (verified=false until a boot confirms it)', file=sys.stderr)


if __name__ == '__main__':
    main()
