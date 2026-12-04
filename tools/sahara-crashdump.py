#!/usr/bin/env python3
# Qualcomm crashdump (USB 05c6:900e, Sahara "memory debug" mode) helper, standard library only.
#   sudo python3 -I tools/sahara-crashdump.py list            # print the device's debug region table
#   sudo python3 -I tools/sahara-crashdump.py dump OUTDIR     # save the SMALL regions (never DDR), then reset
#   sudo python3 -I tools/sahara-crashdump.py quick           # print the reset-status registers, then reset
#   sudo python3 -I tools/sahara-crashdump.py reset           # just reboot the phone out of crashdump
# (sudo is not needed with a udev uaccess rule for 05c6:900e.) Use ONE session per crash: repeated
# USB port resets can wedge the crashdump USB stack until a Power+VolDown restart.
# Reads only what the phone offers in crashdump and then asks it to reset (normal boot -> Android).
# Regions whose name starts with DDR (RAM contents, personal data) are never read.
# Protocol: Sahara v2 (HELLO/HELLO_RESP, MEMORY_DEBUG[_64], MEMORY_READ[_64], RESET), as documented
# by Qualcomm's public Sahara spec and implemented by open tools; written from the spec here.
import ctypes, fcntl, glob, os, struct, sys, time

VID, PID = 0x05C6, 0x900E
MAX_SMALL = 4 << 20          # only regions up to 4 MiB are saved
CHUNK = 0x10000

class Bulk(ctypes.Structure):
    _fields_ = [("ep", ctypes.c_uint), ("len", ctypes.c_uint), ("timeout", ctypes.c_uint),
                ("data", ctypes.c_void_p)]

def _ioc(d, t, nr, size):
    return (d << 30) | (size << 16) | (ord(t) << 8) | nr

USBDEVFS_BULK = _ioc(3, 'U', 2, ctypes.sizeof(Bulk))
USBDEVFS_CLAIMINTERFACE = _ioc(2, 'U', 15, 4)
USBDEVFS_RELEASEINTERFACE = _ioc(2, 'U', 16, 4)

class DisconnectClaim(ctypes.Structure):
    _fields_ = [("interface", ctypes.c_uint), ("flags", ctypes.c_uint), ("driver", ctypes.c_char * 256)]

USBDEVFS_DISCONNECT_CLAIM = _ioc(2, 'U', 27, ctypes.sizeof(DisconnectClaim))


def find_device():
    for d in glob.glob("/sys/bus/usb/devices/*"):
        try:
            v = int(open(d + "/idVendor").read(), 16)
            p = int(open(d + "/idProduct").read(), 16)
        except (OSError, ValueError):
            continue
        if (v, p) != (VID, PID):
            continue
        bus = int(open(d + "/busnum").read())
        dev = int(open(d + "/devnum").read())
        ep_in = ep_out = None
        for e in glob.glob(d + "/" + os.path.basename(d) + ":1.0/ep_*"):
            if open(e + "/type").read().strip() != "Bulk":
                continue
            addr = int(open(e + "/bEndpointAddress").read(), 16)
            if addr & 0x80:
                ep_in = addr
            else:
                ep_out = addr
        return "/dev/bus/usb/%03d/%03d" % (bus, dev), ep_in, ep_out
    return None, None, None


class Dev:
    def __init__(self):
        path, self.ep_in, self.ep_out = find_device()
        if not path or self.ep_in is None or self.ep_out is None:
            sys.exit("no 05c6:900e crashdump device (or no bulk endpoints)")
        try:
            self.fd = os.open(path, os.O_RDWR)
        except PermissionError:
            sys.exit("%s is root-only: run with sudo, or add a udev uaccess rule for 05c6:900e" % path)
        dc = DisconnectClaim(0, 0, b"")
        try:
            fcntl.ioctl(self.fd, USBDEVFS_DISCONNECT_CLAIM, dc)
        except OSError:
            fcntl.ioctl(self.fd, USBDEVFS_CLAIMINTERFACE, struct.pack("I", 0))

    def read(self, n=0x10000, timeout=5000):
        buf = ctypes.create_string_buffer(n)
        b = Bulk(self.ep_in, n, timeout, ctypes.addressof(buf))
        got = fcntl.ioctl(self.fd, USBDEVFS_BULK, b)
        return buf.raw[:got]

    def write(self, data, timeout=5000):
        buf = ctypes.create_string_buffer(data, len(data))
        b = Bulk(self.ep_out, len(data), timeout, ctypes.addressof(buf))
        return fcntl.ioctl(self.fd, USBDEVFS_BULK, b)

    def close(self):
        try:
            fcntl.ioctl(self.fd, USBDEVFS_RELEASEINTERFACE, struct.pack("I", 0))
        except OSError:
            pass
        os.close(self.fd)


USBDEVFS_RESET = (ord('U') << 8) | 20


def open_with_hello():
    """Open the device and read its HELLO. If an earlier session left the target mid-protocol
    (no HELLO), a USB port reset makes the crashdump code re-enumerate and say HELLO again."""
    d = Dev()
    try:
        for _ in range(4):
            pkt = d.read(0x30, timeout=3000)
            if len(pkt) >= 24 and struct.unpack_from("<I", pkt)[0] == 1:
                return d, pkt
            print("skipping %d-byte packet %s" % (len(pkt), pkt[:16].hex()))
    except TimeoutError:
        pass
    print("no HELLO: USB port reset")
    try:
        fcntl.ioctl(d.fd, USBDEVFS_RESET, 0)
    except OSError:
        pass                    # ENODEV: it already re-enumerated
    try:
        os.close(d.fd)
    except OSError:
        pass
    for _ in range(20):
        time.sleep(0.5)
        if find_device()[0]:
            break
    time.sleep(1)
    d = Dev()
    return d, d.read(0x30, timeout=8000)


def hello(d, pkt):
    cmd, ln, ver, vmin, maxlen, mode = struct.unpack_from("<6I", pkt)
    if cmd != 1:
        sys.exit("expected Sahara HELLO, got cmd %#x (%d bytes)" % (cmd, len(pkt)))
    print("HELLO: version %d (min %d) mode %d" % (ver, vmin, mode))
    d.write(struct.pack("<6I6I", 2, 0x30, 2, 1, 0, mode, 0, 0, 0, 0, 0, 0))
    pkt = d.read(0x18)
    cmd = struct.unpack_from("<I", pkt)[0]
    if cmd == 0x09:
        _, _, addr, length = struct.unpack_from("<4I", pkt)
        return addr, length, False
    if cmd == 0x10:
        _, _, addr, length = struct.unpack_from("<IIQQ", pkt)
        return addr, length, True
    sys.exit("expected MEMORY_DEBUG, got cmd %#x: %s" % (cmd, pkt.hex()))


def mem_read(d, addr, length, is64):
    out = bytearray()
    while len(out) < length:
        n = min(CHUNK, length - len(out))
        a = addr + len(out)
        if is64:
            d.write(struct.pack("<IIQQ", 0x11, 0x18, a, n))
        else:
            d.write(struct.pack("<4I", 0x0A, 0x10, a, n))
        part = b""
        while len(part) < n:
            got = d.read(n - len(part))
            if len(part) == 0 and len(got) == 0x10 and struct.unpack_from("<I", got)[0] == 0x03:
                sys.exit("device refused MEMORY_READ at %#x (+%#x): %s" % (a, n, got.hex()))
            part += got
        if n % 512 == 0:
            # A transfer that ends on a packet boundary is closed by a zero-length packet; the
            # target will not take the next command until the host has read it.
            try:
                d.read(512, timeout=200)
            except TimeoutError:
                pass
        out += part
    return bytes(out)


def table(d, addr, length, is64):
    raw = mem_read(d, addr, length, is64)
    fmt, size = ("<QQQ20s20s", 64) if is64 else ("<III20s20s", 52)
    rows = []
    for i in range(0, len(raw) - size + 1, size):
        pref, base, ln, desc, name = struct.unpack_from(fmt, raw, i)
        rows.append((base, ln, desc.split(b"\0")[0].decode(errors="replace"),
                     name.split(b"\0")[0].decode(errors="replace")))
    return rows


def reset(d):
    d.write(struct.pack("<II", 0x07, 8))
    try:
        r = d.read(8, timeout=2000)
        print("RESET_RESP" if r[:4] == b"\x08\0\0\0" else "reset reply %s" % r.hex())
    except OSError:
        print("reset sent (no reply: the phone is rebooting)")


def main():
    if len(sys.argv) < 2 or sys.argv[1] not in ("list", "dump", "quick", "reset"):
        sys.exit("usage: sahara-crashdump.py list|dump OUTDIR|quick|reset")
    d, pkt = open_with_hello()
    try:
        addr, length, is64 = hello(d, pkt)
        if sys.argv[1] == "reset":
            reset(d)
            return
        rows = table(d, addr, length, is64)
        if sys.argv[1] == "quick":
            for base, ln, desc, name in rows:
                if name in ("RST_STAT.BIN", "PMIC_PON.BIN", "FSM_STS.BIN", "FSM_CTRL.BIN", "DBG_EN.BIN"):
                    print("%-14s %s" % (name, mem_read(d, base, ln, is64).hex()))
            reset(d)
            return
        for base, ln, desc, name in rows:
            print("%#014x %#10x  %-20s %s" % (base, ln, name, desc))
        if sys.argv[1] == "dump":
            out = sys.argv[2]
            os.makedirs(out, exist_ok=True)
            for base, ln, desc, name in rows:
                if (name.upper().startswith("DDR") or desc.upper().startswith("DDR") or ln > MAX_SMALL or ln == 0
                        or name.startswith("sbl_pmic")):    # PMIC pseudo-region: its read stalls
                    continue
                safe = "".join(c if c.isalnum() or c in "._-" else "_" for c in (name or desc or hex(base)))
                data = mem_read(d, base, ln, is64)
                open(os.path.join(out, safe), "wb").write(data)
                print("saved %s (%d bytes)" % (safe, len(data)))
            reset(d)
    finally:
        d.close()


if __name__ == "__main__":
    main()
