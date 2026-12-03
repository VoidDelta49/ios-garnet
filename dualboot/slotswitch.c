/*
 * slotswitch - garnet dual boot's one-shot slot switch.
 *
 * The iOS shim lives in boot_b; Android stays on slot A. Qualcomm's ABL
 * keeps the A/B state in the GPT attribute bits of boot_a / boot_b:
 *
 *   bit 48-49 priority, 50 active, 51-53 retry count, 54 successful, 55 unbootable
 *
 * When ABL starts an active slot that is not "successful", it decrements
 * the retry count; at 0 it marks the slot unbootable and falls back to the
 * other one. Nothing in iOS ever marks slot B successful, so:
 *
 * (Android is whichever slot is active now - B after some OTAs - and the
 * shim goes in the other one; below, "B" means that other slot.)
 *
 *   slotswitch DEV ios-once   B active, retry 1, A stays successful
 *       -> next boot: ABL decrements B to 0 and boots the shim (iOS)
 *       -> the boot after that: B has no tries left -> back to Android
 *
 * No PC, no button combo, no recovery: "reboot into iOS" from Android, and
 * any reboot of iOS (or a forced one, Power held) lands in Android again.
 *
 *   slotswitch DEV status
 *   slotswitch DEV ios-once [N]   N boots of iOS before falling back (1-7)
 *   slotswitch DEV android        A active, B inactive
 *
 * DEV is the whole LUN that holds boot_a/boot_b (dualboot/reboot-ios.sh
 * finds it). Both GPT copies are checked before and rewritten with fresh
 * CRCs after; only the attribute words of boot_a/boot_b change. Builds
 * freestanding for aarch64 Android (no libc, raw syscalls) and with libc
 * on the host for tests against disk images (dualboot/test.sh).
 */
#include <stdint.h>
#include <stddef.h>

#define ATT_PRIO_SHIFT	48
#define ATT_ACTIVE	(1ULL << 50)
#define ATT_RETRY_SHIFT	51
#define ATT_SUCCESS	(1ULL << 54)
#define ATT_UNBOOT	(1ULL << 55)
#define ATT_PRIO	(3ULL << ATT_PRIO_SHIFT)
#define ATT_RETRY	(7ULL << ATT_RETRY_SHIFT)
#define ATT_MASK	(ATT_PRIO | ATT_ACTIVE | ATT_RETRY | ATT_SUCCESS | ATT_UNBOOT)

#define MAX_SS		4096
#define MAX_ENT_BYTES	(256 * 128)

/* ---------------- syscall layer ---------------- */
#ifdef FREESTANDING
static long sys6(long n, long a, long b, long c, long d)
{
	register long x8 __asm__("x8") = n;
	register long x0 __asm__("x0") = a;
	register long x1 __asm__("x1") = b;
	register long x2 __asm__("x2") = c;
	register long x3 __asm__("x3") = d;
	__asm__ volatile("svc #0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2), "r"(x3) : "memory", "cc");
	return x0;
}
#define O_RDONLY 0
#define O_RDWR 2
#define AT_FDCWD -100
static int sys_open(const char *p, int fl) { return (int)sys6(56, AT_FDCWD, (long)p, fl, 0); }
static long sys_pread(int fd, void *b, size_t n, long off) { return sys6(67, fd, (long)b, (long)n, off); }
static long sys_pwrite(int fd, const void *b, size_t n, long off) { return sys6(68, fd, (long)b, (long)n, off); }
static long sys_size(int fd) { return sys6(62, fd, 0, 2, 0); }	/* lseek SEEK_END */
static int sys_fsync(int fd) { return (int)sys6(82, fd, 0, 0, 0); }
static void sys_write(int fd, const char *s, size_t n) { sys6(64, fd, (long)s, (long)n, 0); }
static __attribute__((noreturn)) void sys_exit(int c) { sys6(94, c, 0, 0, 0); for (;;) ; }	/* exit_group */
void *memset(void *d, int c, size_t n) { unsigned char *p = d; while (n--) *p++ = (unsigned char)c; return d; }
void *memcpy(void *d, const void *s, size_t n) { unsigned char *p = d; const unsigned char *q = s; while (n--) *p++ = *q++; return d; }
static int memcmp_(const void *a, const void *b, size_t n) { const unsigned char *p = a, *q = b; for (; n; n--, p++, q++) if (*p != *q) return *p - *q; return 0; }
#else
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static int sys_open(const char *p, int fl) { return open(p, fl); }
static long sys_pread(int fd, void *b, size_t n, long off) { return pread(fd, b, n, off); }
static long sys_pwrite(int fd, const void *b, size_t n, long off) { return pwrite(fd, b, n, off); }
static long sys_size(int fd) { return lseek(fd, 0, SEEK_END); }
static int sys_fsync(int fd) { return fsync(fd); }
static void sys_write(int fd, const char *s, size_t n) { if (write(fd, s, n) < 0) {} }
static void sys_exit(int c) { exit(c); }
#define memcmp_ memcmp
#endif

static size_t slen(const char *s) { size_t n = 0; while (s[n]) n++; return n; }
static int seq(const char *a, const char *b) { while (*a && *a == *b) a++, b++; return *a == *b; }
static void out(const char *s) { sys_write(1, s, slen(s)); }
static void die(const char *s) { sys_write(2, "slotswitch: ", 12); sys_write(2, s, slen(s)); sys_write(2, "\n", 1); sys_exit(1); }
static void outnum(uint64_t v)
{
	char b[24]; int i = 23; b[i] = 0;
	do { b[--i] = (char)('0' + v % 10); v /= 10; } while (v);
	out(b + i);
}

static uint32_t crc32(const uint8_t *p, size_t n)
{
	uint32_t c = 0xffffffffu;
	while (n--) {
		c ^= *p++;
		for (int k = 0; k < 8; k++)
			c = (c >> 1) ^ (0xedb88320u & -(c & 1));
	}
	return ~c;
}

static uint32_t le32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }
static uint64_t le64(const uint8_t *p) { return le32(p) | (uint64_t)le32(p + 4) << 32; }
static void put32(uint8_t *p, uint32_t v) { for (int i = 0; i < 4; i++) p[i] = (uint8_t)(v >> 8 * i); }
static void put64(uint8_t *p, uint64_t v) { for (int i = 0; i < 8; i++) p[i] = (uint8_t)(v >> 8 * i); }

struct gpt {
	uint8_t hdr[MAX_SS];
	uint8_t ent[MAX_ENT_BYTES];
	uint64_t elba;
	uint32_t n, esz, hsz;
};

static int fd;
static uint32_t ss;
static struct gpt pri, bak;

static void rd(void *b, size_t n, uint64_t off)
{
	if (sys_pread(fd, b, n, (long)off) != (long)n)
		die("read failed");
}

static void wr(const void *b, size_t n, uint64_t off)
{
	if (sys_pwrite(fd, b, n, (long)off) != (long)n)
		die("WRITE FAILED - check both GPT copies before rebooting (slotswitch DEV status)");
}

static void load(struct gpt *g, uint64_t lba)
{
	rd(g->hdr, ss, lba * ss);
	if (memcmp_(g->hdr, "EFI PART", 8))
		die("no GPT header where expected");
	g->hsz = le32(g->hdr + 12);
	if (g->hsz < 92 || g->hsz > ss)
		die("bad GPT header size");
	uint8_t h[MAX_SS];
	memcpy(h, g->hdr, g->hsz);
	put32(h + 16, 0);
	if (crc32(h, g->hsz) != le32(g->hdr + 16))
		die("GPT header CRC mismatch: refusing to touch this disk");
	if (le64(g->hdr + 24) != lba)
		die("GPT header my_lba mismatch");
	g->elba = le64(g->hdr + 72);
	g->n = le32(g->hdr + 80);
	g->esz = le32(g->hdr + 84);
	if (g->esz < 128 || (uint64_t)g->n * g->esz > MAX_ENT_BYTES)
		die("unexpected GPT entry array size");
	rd(g->ent, (size_t)g->n * g->esz, g->elba * ss);
	if (crc32(g->ent, (size_t)g->n * g->esz) != le32(g->hdr + 88))
		die("GPT entry array CRC mismatch: refusing to touch this disk");
}

static void store(struct gpt *g)
{
	size_t len = (size_t)g->n * g->esz;
	put32(g->hdr + 88, crc32(g->ent, len));
	put32(g->hdr + 16, 0);
	put32(g->hdr + 16, crc32(g->hdr, g->hsz));
	wr(g->ent, len, g->elba * ss);
	wr(g->hdr, ss, le64(g->hdr + 24) * ss);
}

/* entry index of an ASCII partition name, or -1 */
static int find(const char *name)
{
	for (uint32_t i = 0; i < pri.n; i++) {
		const uint8_t *e = pri.ent + (size_t)i * pri.esz;
		int ok = 1;
		for (int c = 0; c < 36 && ok; c++) {
			uint16_t ch = (uint16_t)(e[56 + 2 * c] | e[57 + 2 * c] << 8);
			ok = ch == (uint8_t)name[c];
			if (ok && !name[c])
				break;
		}
		if (ok)
			return (int)i;
	}
	return -1;
}

static uint64_t attr(int i) { return le64(pri.ent + (size_t)i * pri.esz + 48); }
static void set_attr(int i, uint64_t v)
{
	put64(pri.ent + (size_t)i * pri.esz + 48, v);
	put64(bak.ent + (size_t)i * bak.esz + 48, v);
}

static void show(const char *name, int i)
{
	uint64_t a = attr(i);
	out(name);
	out(a & ATT_ACTIVE ? "  ACTIVE  " : "  inactive");
	out("  priority="); outnum((a & ATT_PRIO) >> ATT_PRIO_SHIFT);
	out("  tries="); outnum((a & ATT_RETRY) >> ATT_RETRY_SHIFT);
	out(a & ATT_SUCCESS ? "  successful" : "  not-successful");
	out(a & ATT_UNBOOT ? "  UNBOOTABLE\n" : "  bootable\n");
}

int main(int argc, char **argv)
{
	if (argc < 3)
		die("usage: slotswitch DEVICE status|ios-once [N]|android");
	const char *dev = argv[1], *cmd = argv[2];
	int ro = seq(cmd, "status");
	if (!ro && !seq(cmd, "ios-once") && !seq(cmd, "android"))
		die("unknown command");
	fd = sys_open(dev, ro ? O_RDONLY : O_RDWR);
	if (fd < 0)
		die("cannot open device (root?)");

	/* sector size: where the primary header is */
	static uint8_t probe[MAX_SS];
	ss = 0;
	for (uint32_t s = 512; s <= MAX_SS && !ss; s <<= 3) {
		rd(probe, 8, s);
		if (!memcmp_(probe, "EFI PART", 8))
			ss = s;
	}
	if (!ss)
		die("no GPT on this device");
	load(&pri, 1);
	uint64_t alt = le64(pri.hdr + 32);
	long size = sys_size(fd);
	if (size > 0 && alt != (uint64_t)size / ss - 1)
		die("backup GPT is not at the end of the device: wrong device?");
	load(&bak, alt);
	if (pri.n != bak.n || pri.esz != bak.esz || memcmp_(pri.ent, bak.ent, (size_t)pri.n * pri.esz))
		die("primary and backup GPT differ: refusing to edit");

	int a = find("boot_a"), b = find("boot_b");
	if (a < 0 || b < 0)
		die("boot_a/boot_b not on this device");

	if (ro) {
		show("boot_a", a);
		show("boot_b", b);
		return 0;
	}
	/*
	 * Android is the slot that is active now (after an OTA that can be B);
	 * iOS is the other one. "android" picks the slot still marked
	 * successful, so it also undoes a pending ios-once.
	 */
	uint64_t va = attr(a), vb = attr(b);
	int a_act = !!(va & ATT_ACTIVE), b_act = !!(vb & ATT_ACTIVE);
	if (a_act + b_act != 1)
		die("not exactly one active slot: fix with `fastboot set_active a` first");
	uint64_t *vand, *vios;
	if (seq(cmd, "ios-once")) {
		uint64_t tries = 1;
		if (argc > 3) {
			tries = (uint64_t)(argv[3][0] - '0');
			if (argv[3][1] || tries < 1 || tries > 7)
				die("N must be 1-7");
		}
		vand = a_act ? &va : &vb;
		vios = a_act ? &vb : &va;
		if (!(*vand & ATT_SUCCESS) || (*vand & ATT_UNBOOT))
			die("the running Android slot is not marked successful+bootable: not switching away from it");
		*vand = (*vand & ~(ATT_ACTIVE | ATT_PRIO)) | (2ULL << ATT_PRIO_SHIFT);
		*vios = (*vios & ~ATT_MASK) | ATT_ACTIVE | (3ULL << ATT_PRIO_SHIFT) | (tries << ATT_RETRY_SHIFT);
		out(a_act ? "iOS slot: b (Android stays on a)\n" : "iOS slot: a (Android stays on b)\n");
	} else {	/* android */
		int a_ok = (va & ATT_SUCCESS) && !(va & ATT_UNBOOT);
		int b_ok = (vb & ATT_SUCCESS) && !(vb & ATT_UNBOOT);
		if (!a_ok && !b_ok)
			die("neither slot is marked successful: use `fastboot set_active a|b` by hand");
		int to_a = a_ok && (!b_ok || a_act);	/* both successful: keep the active one */
		vand = to_a ? &va : &vb;
		vios = to_a ? &vb : &va;
		*vand = (*vand & ~(ATT_UNBOOT | ATT_PRIO)) | ATT_ACTIVE | (3ULL << ATT_PRIO_SHIFT);
		*vios = (*vios & ~(ATT_ACTIVE | ATT_PRIO)) | (2ULL << ATT_PRIO_SHIFT);
		out(to_a ? "Android slot: a\n" : "Android slot: b\n");
	}
	set_attr(a, va);
	set_attr(b, vb);
	store(&bak);	/* backup first: a torn write leaves the primary intact */
	store(&pri);
	if (sys_fsync(fd))
		die("fsync failed");
	/* read both back */
	load(&pri, 1);
	load(&bak, alt);
	if (attr(a) != va || attr(b) != vb || memcmp_(pri.ent, bak.ent, (size_t)pri.n * pri.esz))
		die("VERIFY FAILED after write - do not reboot; run: slotswitch DEV android");
	show("boot_a", a);
	show("boot_b", b);
	return 0;
}

#ifdef FREESTANDING
__attribute__((naked, noreturn)) void _start(void)
{
	__asm__ volatile(
		"mov x29, #0\n"
		"ldr x0, [sp]\n"	/* argc */
		"add x1, sp, #8\n"	/* argv */
		"bl main_trampoline\n");
}
__attribute__((used, noreturn)) void main_trampoline(long argc, char **argv)
{
	sys_exit(main((int)argc, argv));
}
#endif
