/*
 * Boot menu (dual boot without touching the GPT or the A/B slots).
 *
 * tools/mkchooser.py puts Android's own kernel Image behind the XNU payload
 * in our kernel field and records it in the arm64 header's reserved words:
 *   res2 (0x20) = "SWMENU01", res3 (0x28) = file offset of Android's Image
 *   (2 MiB aligned), res4 (0x30) = its length in the file.
 * The boot image's ramdisk and cmdline are Android's, so ABL prepares the DTB,
 * initrd and bootconfig exactly as for the stock boot.img. Choosing Android
 * jumps to that Image in the state ABL gave us: EL1, MMU and D-cache off,
 * x0 = DTB, other CPUs off, GIC untouched. Nothing here writes to storage.
 */
#include <stdint.h>
#include "console.h"
#include "fdt.h"
#include "keys.h"
#include "menu.h"
#include "menuui.h"

extern char _head[];
void boot_linux(uintptr_t entry, uintptr_t dtb) __attribute__((noreturn));

#define SZ_2M			0x200000UL
#define IMEM_RESTART_REASON	0x146aa65cUL	/* same as shim.c: reason read by ABL */
#define RESTART_BOOTLOADER	0x77665500U
#define RESTART_RECOVERY	0x77665502U	/* ABL RECOVERY_MODE; IMEM path unverified on garnet */
#define PSCI_SYSTEM_OFF		0x84000008UL
#define PSCI_SYSTEM_RESET	0x84000009UL

#define TIMEOUT_MS	5000

/* Local string arrays make the compiler emit memcpy; bytewise (MMU off,
 * strict alignment) and volatile so it cannot turn into a call to itself. */
void *memcpy(void *d, const void *s, unsigned long n)
{
	volatile char *dp = d;
	const volatile char *sp = s;
	while (n--)
		*dp++ = *sp++;
	return d;
}

static inline uint64_t rsr_cntpct(void)
{
	uint64_t v;
	__asm__ volatile("isb; mrs %0, cntpct_el0" : "=r"(v));
	return v;
}

static inline uint64_t rsr_cntfrq(void)
{
	uint64_t v;
	__asm__ volatile("mrs %0, cntfrq_el0" : "=r"(v));
	return v;
}

static void delay_ms(unsigned ms)
{
	uint64_t end = rsr_cntpct() + rsr_cntfrq() / 1000 * ms;
	while (rsr_cntpct() < end)
		;
}

static void __attribute__((noreturn)) psci(uint64_t fn)
{
	register uint64_t x0 __asm__("x0") = fn;
	__asm__ volatile("dsb sy; smc #0" : "+r"(x0) : : "x1", "x2", "x3", "memory");
	for (;;)
		__asm__ volatile("wfe");
}

static uint64_t hdr(int word)
{
	return ((const volatile uint64_t *)_head)[word];
}

int menu_present(void)
{
	const volatile char *m = (const volatile char *)_head + 0x20;
	const char want[8] = { 'S', 'W', 'M', 'E', 'N', 'U', '0', '1' };
	for (int i = 0; i < 8; i++)
		if (m[i] != want[i])
			return 0;
	return hdr(5) != 0 && hdr(6) != 0;
}

/* Android's Image moved (if needed) to a 2 MiB boundary; 0 + message on error. */
static uintptr_t android_entry(uintptr_t dtb, const char **why)
{
	uintptr_t base = (uintptr_t)_head;
	uintptr_t src = base + hdr(5);
	uint64_t len = hdr(6);
	const volatile uint64_t *ah = (const volatile uint64_t *)src;

	if ((uint32_t)(ah[7] & 0xffffffffU) != 0x644d5241U) {	/* "ARM\x64" at 0x38 */
		*why = "Android Image: bad magic";
		return 0;
	}
	uint64_t text_off = ah[1], isz = ah[2];
	uint64_t need = isz > len ? isz : len;
	uintptr_t dst = ((src - text_off + SZ_2M - 1) & ~(SZ_2M - 1)) + text_off;
	if (dst + need > base + hdr(2)) {
		*why = "Android Image: outside the loaded region";
		return 0;
	}
	/* ABL placed the DTB and initrd outside our image_size; check anyway. */
	uint64_t rs = 0, re = 0;
	fdt_chosen_u64(dtb, "linux,initrd-start", &rs);
	fdt_chosen_u64(dtb, "linux,initrd-end", &re);
	if ((dtb >= dst && dtb < dst + need) || (re > dst && rs < dst + need)) {
		*why = "Android Image overlaps DTB/initrd";
		return 0;
	}
	if (dst != src) {
		/* dst > src: copy downwards from the end (8-byte units, offsets are 4K aligned) */
		volatile uint64_t *d = (volatile uint64_t *)dst;
		const volatile uint64_t *s = (const volatile uint64_t *)src;
		for (uint64_t i = (len + 7) / 8; i-- > 0;)
			d[i] = s[i];
	}
	return dst;
}

static void __attribute__((noreturn)) fail(const char *why)
{
	ui_status(why, 1);
	delay_ms(10000);
	psci(PSCI_SYSTEM_RESET);
}

static void __attribute__((noreturn)) boot_android(uintptr_t dtb)
{
	const char *why = 0;
	uint64_t sctlr;

	__asm__ volatile("mrs %0, sctlr_el1" : "=r"(sctlr));
	if (sctlr & 5)	/* M or C: our own boot protocol was violated */
		fail("MMU/cache on: cannot start Android");
	ui_status("Starting Android", 0);
	uintptr_t entry = android_entry(dtb, &why);
	if (!entry)
		fail(why);
	ui_black();
	boot_linux(entry, dtb);
}

/*
 * Restart into recovery/fastboot. garnet's ABL ignored the IMEM word alone
 * (2026-12-05: Recovery came up as a normal boot), so the reason also goes
 * where Linux puts it: the PMK8350 SDAM cell. The IMEM word is kept for
 * platforms that read it.
 */
static void __attribute__((noreturn)) restart_to(uint8_t pmic, uint32_t imem, const char *msg)
{
	uint8_t before, after;
	int rc = pmic_reboot_reason(pmic, &before, &after);
	char s[] = "...... (sdam 48: .. -> .., rc .)";
	const char *hex = "0123456789ABCDEF";

	*(volatile uint32_t *)IMEM_RESTART_REASON = imem;
	s[17] = hex[before >> 4];
	s[18] = hex[before & 15];
	s[23] = hex[after >> 4];
	s[24] = hex[after & 15];
	s[30] = rc ? (char)('0' - rc) : '0';
	ui_status(msg, rc != 0);
	ui_debug_line(s + 7);
	delay_ms(rc ? 6000 : 1200);
	psci(PSCI_SYSTEM_RESET);
}

void menu_run(uintptr_t dtb)
{
	int sel = MENU_ANDROID;
	uint64_t rs = 0, re = 0;

	fdt_chosen_u64(dtb, "linux,initrd-start", &rs);
	fdt_chosen_u64(dtb, "linux,initrd-end", &re);
	ui_page();
	ui_items(sel);
	ui_debug((uintptr_t)_head, dtb, rs, re);
	if (!keys_init())
		ui_status("Keys unreadable: starting Android", 1);
	else
		ui_countdown(TIMEOUT_MS, TIMEOUT_MS);

	unsigned prev = keys_read();	/* keys held at entry count only once released */
	uint64_t f = rsr_cntfrq(), t0 = rsr_cntpct(), next = t0;
	int counting = 1;
	for (;;) {
		unsigned now = keys_read(), hit = now & ~prev;
		prev = now;
		if (hit) {
			if (counting) {
				counting = 0;
				ui_countdown(-1, TIMEOUT_MS);
			}
			if (hit & KEY_POWER)
				break;
			int old = sel;
			if (hit & KEY_VOLDOWN)
				sel = (sel + 1) % MENU_NITEMS;
			if (hit & KEY_VOLUP)
				sel = (sel + MENU_NITEMS - 1) % MENU_NITEMS;
			if (sel != old)
				ui_select(old, sel);
		}
		uint64_t t = rsr_cntpct();
		if (counting && t >= next) {
			int left = TIMEOUT_MS - (int)((t - t0) * 1000 / f);
			if (left <= 0) {
				sel = MENU_ANDROID;
				break;
			}
			ui_countdown(left, TIMEOUT_MS);
			next = t + f / 20;	/* bar: 20 updates a second */
		}
		delay_ms(10);
	}

	switch (sel) {
	case MENU_ANDROID:
		boot_android(dtb);
	case MENU_RECOVERY:
		restart_to(REBOOT_RECOVERY, RESTART_RECOVERY, "Restarting to recovery");
	case MENU_FASTBOOT:
		restart_to(REBOOT_BOOTLOADER, RESTART_BOOTLOADER, "Restarting to fastboot");
	case MENU_OFF:
		ui_status("Powering off", 0);
		delay_ms(500);
		psci(PSCI_SYSTEM_OFF);
	default:
		ui_status("Starting iOS", 0);
		return;		/* the caller continues with the XNU loader */
	}
}
