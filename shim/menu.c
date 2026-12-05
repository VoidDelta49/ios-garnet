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

extern char _head[];
void boot_linux(uintptr_t entry, uintptr_t dtb) __attribute__((noreturn));

#define SZ_2M			0x200000UL
#define IMEM_RESTART_REASON	0x146aa65cUL	/* same as shim.c: reason read by ABL */
#define RESTART_BOOTLOADER	0x77665500U
#define PSCI_SYSTEM_OFF		0x84000008UL
#define PSCI_SYSTEM_RESET	0x84000009UL

#define BLACK	0xff000000U
#define GREY	0xff303030U
#define DIM	0xffa0a0a0U

#define TIMEOUT_S	5

enum { ITEM_ANDROID, ITEM_IOS, ITEM_FASTBOOT, ITEM_OFF, NITEMS };

/* Local string arrays below make the compiler emit memcpy; bytewise (MMU off,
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

static const char *item_name(int i)
{
	switch (i) {
	case ITEM_ANDROID: return "Android";
	case ITEM_IOS: return "iOS";
	case ITEM_FASTBOOT: return "Fastboot";
	default: return "Power off";
	}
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

static void fmt_hex(char *p, uint64_t v)
{
	for (int i = 0; i < 9; i++)
		p[i] = "0123456789ABCDEF"[(v >> (4 * (8 - i))) & 0xf];
}

/* Bottom line: where things are, so a failed handoff can be read off a photo. */
static void draw_debug(uintptr_t dtb)
{
	uint64_t rs = 0, re = 0;
	fdt_chosen_u64(dtb, "linux,initrd-start", &rs);
	fdt_chosen_u64(dtb, "linux,initrd-end", &re);
	char s[] = "img ......... dtb ......... rd .........-.........";
	fmt_hex(s + 4, (uintptr_t)_head);
	fmt_hex(s + 18, dtb);
	fmt_hex(s + 31, rs);
	fmt_hex(s + 41, re);
	con_band(FB_H - 120, s, 2, DIM, BLACK);
}

static int items_y;

static void draw_items(int sel)
{
	int y = items_y;
	for (int i = 0; i < NITEMS; i++) {
		y = con_band(y, item_name(i), 6, i == sel ? BLACK : WHITE, i == sel ? WHITE : GREY);
		y += 24;
	}
}

static void draw_status(const char *s, uint32_t fg)
{
	con_band(items_y + NITEMS * (6 * 24 + 24) + 40, s, 3, fg, BLACK);
}

static void draw_countdown(int left)
{
	char s[] = "Android in 5 s";
	if (left < 0) {
		draw_status("Vol +/- move   Power select", DIM);
		return;
	}
	s[11] = (char)('0' + (left > 9 ? 9 : left));
	draw_status(s, WHITE);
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

static void __attribute__((noreturn)) boot_android(uintptr_t dtb)
{
	const char *why = 0;
	uint64_t sctlr;

	__asm__ volatile("mrs %0, sctlr_el1" : "=r"(sctlr));
	if (sctlr & 5) {	/* M or C: our own boot protocol was violated */
		draw_status("MMU/cache on: cannot start Android", RED);
		delay_ms(10000);
		psci(PSCI_SYSTEM_RESET);
	}
	uintptr_t entry = android_entry(dtb, &why);
	if (!entry) {
		draw_status(why, RED);
		delay_ms(10000);
		psci(PSCI_SYSTEM_RESET);
	}
	draw_status("Starting Android", WHITE);
	con_clear(BLACK);
	boot_linux(entry, dtb);
}

void menu_run(uintptr_t dtb)
{
	int sel = ITEM_ANDROID, left = TIMEOUT_S;
	int keys = keys_init();

	con_clear(BLACK);
	int y = con_band(420, "garnet", 8, WHITE, BLACK);
	con_band(y + 8, keys ? "choose a system" : "keys unreadable: Android in 5 s", 3,
		 keys ? DIM : RED, BLACK);
	items_y = y + 160;
	draw_items(sel);
	draw_countdown(left);
	draw_debug(dtb);

	unsigned prev = keys_read();	/* keys held at entry count only once released */
	uint64_t f = rsr_cntfrq(), tick = rsr_cntpct() + f;
	for (;;) {
		unsigned now = keys_read(), hit = now & ~prev;
		prev = now;
		if (hit) {
			if (left >= 0) {
				left = -1;
				draw_countdown(left);
			}
			if (hit & KEY_POWER)
				break;
			if (hit & KEY_VOLDOWN)
				sel = (sel + 1) % NITEMS;
			if (hit & KEY_VOLUP)
				sel = (sel + NITEMS - 1) % NITEMS;
			draw_items(sel);
		}
		if (left >= 0 && rsr_cntpct() >= tick) {
			tick += f;
			if (--left < 0) {
				sel = ITEM_ANDROID;
				break;
			}
			draw_countdown(left);
		}
		delay_ms(20);
	}

	switch (sel) {
	case ITEM_ANDROID:
		boot_android(dtb);
	case ITEM_FASTBOOT:
		draw_status("Rebooting to fastboot", WHITE);
		*(volatile uint32_t *)IMEM_RESTART_REASON = RESTART_BOOTLOADER;
		psci(PSCI_SYSTEM_RESET);
	case ITEM_OFF:
		draw_status("Powering off", WHITE);
		delay_ms(500);
		psci(PSCI_SYSTEM_OFF);
	default:
		return;		/* iOS: the caller continues with the XNU loader */
	}
}
