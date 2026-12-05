/*
 * Hardware keys, read only, with the MMU off (Device memory).
 */
#include <stdint.h>
#include "keys.h"

static inline uint32_t rd32(uintptr_t a) { return *(volatile uint32_t *)a; }
static inline void wr32(uintptr_t a, uint32_t v) { *(volatile uint32_t *)a = v; }

static void delay_ms(unsigned ms)
{
	uint64_t f, t, end;
	__asm__ volatile("mrs %0, cntfrq_el0" : "=r"(f));
	__asm__ volatile("isb; mrs %0, cntpct_el0" : "=r"(t));
	end = t + f / 1000 * ms;
	do
		__asm__ volatile("isb; mrs %0, cntpct_el0" : "=r"(t));
	while (t < end);
}

/*
 * Keys, read only (the kernel's bsd/dev/sweet_keys.c, kunzite == garnet
 * live FDT): PMIC arbiter v7 at spmi@c42d000 (cnfg 0xc42d000, core 0xc400000,
 * obsrvr 0xc440000, EE 0). Power/Volume-down = PMK8350 (SID 0) PON_HLOS RT_STS
 * 0x1310 bits 7/6; Volume-up = PM6450 (SID 1) GPIO1 RT_STS 0x8810 bit 0, active
 * low. The only write is the observer channel's EXT_READL command.
 *
 * Why: a long Power press (or Power+VolDown) while the shim parked was a hard
 * PMIC reset, and the garnet came up in Xiaomi's crashdump mode (2026-12-03).
 * A short press now ends the hold with the same PSCI SYSTEM_RESET the 3-minute
 * build uses, which returned to Android.
 */
#define HK_CORE		0x0c400000UL
#define HK_OBS		0x0c440000UL
#define HK_CNFG		0x0c42d000UL
#define HK_NO_APID	0xffffU

static uint32_t hk_rd(uintptr_t a)
{
	uint32_t v = rd32(a);
	__asm__ volatile("dmb oshld" ::: "memory");
	return v;
}

static uint32_t hk_find_apid(uint32_t ppid, uint32_t count)
{
	uint32_t found = HK_NO_APID;
	for (uint32_t i = 0; i < count; i++) {
		uint32_t map = hk_rd(HK_CORE + 0x2000 + 4 * i);
		if (map == 0 || ((map >> 8) & 0xfff) != ppid)
			continue;
		if (found == HK_NO_APID || (hk_rd(HK_CNFG + 4 * i) & 7) == 0)
			found = i;
	}
	return found;
}

static int hk_read(uint32_t apid, uint32_t addr, uint8_t *out)
{
	if (apid == HK_NO_APID)
		return 0;
	uintptr_t ch = HK_OBS + 0x20 * apid;
	__asm__ volatile("dmb oshst" ::: "memory");
	wr32(ch, (1U << 27) | ((addr & 0xff) << 4));	/* EXT_READL, 1 byte */
	__asm__ volatile("dsb osh" ::: "memory");
	for (int i = 0; i < 1000; i++) {
		uint32_t st = hk_rd(ch + 0x08);
		if (st & 1) {
			if (st & 0x0e)
				return 0;
			*out = (uint8_t)hk_rd(ch + 0x18);
			return 1;
		}
		delay_ms(1);
	}
	return 0;
}

static uint32_t pon_apid = HK_NO_APID, gpio_apid = HK_NO_APID;

int keys_init(void)
{
	uint32_t ver = hk_rd(HK_CORE), count = hk_rd(HK_CORE + 4) & 0x7ff;
	uint8_t v;

	pon_apid = gpio_apid = HK_NO_APID;
	if (ver < 0x70000000U || ver >= 0x80000000U || !count || count > 1024)
		return 0;
	pon_apid = hk_find_apid(0x013, count);		/* SID 0, PON 0x13xx */
	gpio_apid = hk_find_apid(0x188, count);		/* SID 1, GPIO1 0x88xx */
	if (!hk_read(pon_apid, 0x1310, &v))
		pon_apid = HK_NO_APID;
	if (!hk_read(gpio_apid, 0x8810, &v))
		gpio_apid = HK_NO_APID;
	return pon_apid != HK_NO_APID || gpio_apid != HK_NO_APID;
}

unsigned keys_read(void)
{
	unsigned k = 0;
	uint8_t v;

	/* PMK8350 PON_HLOS RT_STS: bit 7 KPDPWR (power), bit 6 RESIN (volume down) */
	if (hk_read(pon_apid, 0x1310, &v)) {
		if (v & 0x80)
			k |= KEY_POWER;
		if (v & 0x40)
			k |= KEY_VOLDOWN;
	}
	/* PM6450 GPIO1 RT_STS bit 0, active low: volume up */
	if (hk_read(gpio_apid, 0x8810, &v) && !(v & 1))
		k |= KEY_VOLUP;
	return k;
}

/*
 * One PMIC register write through the arbiter v7 write channel (chnls
 * 0xc500000 + 0x1000 * apid), the routine the iOS kernel uses on garnet for the
 * touch IOVDD GPIO (xnu patch 1004). Only an APID owned by the apps EE (cnfg
 * bits 2:0 == 0) is used; otherwise nothing is written.
 */
#define HK_CHNLS	0x0c500000UL

static int pmic_write(uint32_t sid, uint32_t addr, uint8_t val)
{
	uint32_t ver = hk_rd(HK_CORE), count = hk_rd(HK_CORE + 4) & 0x7ff;
	uint32_t ppid = ((sid & 0xf) << 8) | ((addr >> 8) & 0xff), apid = HK_NO_APID;

	if (ver < 0x70000000U || ver >= 0x80000000U || !count || count > 1024)
		return -1;
	for (uint32_t i = 0; i < count; i++) {
		uint32_t map = hk_rd(HK_CORE + 0x2000 + 4 * i);
		if (map && ((map >> 8) & 0xfff) == ppid && (hk_rd(HK_CNFG + 4 * i) & 7) == 0) {
			apid = i;
			break;
		}
	}
	if (apid == HK_NO_APID)
		return -2;
	uintptr_t ch = HK_CHNLS + 0x1000 * apid;
	__asm__ volatile("dmb oshst" ::: "memory");
	wr32(ch + 0x10, val);				/* WDATA0 */
	wr32(ch + 0x00, (addr & 0xff) << 4);		/* EXT_WRITEL, 1 byte */
	__asm__ volatile("dsb osh" ::: "memory");
	for (int i = 0; i < 1000; i++) {
		uint32_t st = hk_rd(ch + 0x08);
		if (st & 1)
			return (st & 0x0e) ? -3 : 0;
		delay_ms(1);
	}
	return -4;
}

/*
 * Reboot reason as Linux qcom-reboot-reason leaves it for the bootloader
 * (live FDT: reboot_reason -> PMK8350 sdam@7100 cell restart@48, bits 7:1).
 * Read-modify-write keeps bit 0. Returns 0 if the byte reads back as written.
 */
int pmic_reboot_reason(uint8_t reason, uint8_t *before, uint8_t *after)
{
	uint32_t count = hk_rd(HK_CORE + 4) & 0x7ff;
	uint32_t apid = hk_find_apid(0x071, count);	/* SID 0, SDAM 0x71xx */
	uint8_t v = 0;

	*before = *after = 0xff;
	if (!hk_read(apid, 0x7148, &v))
		return -5;
	*before = v;
	int rc = pmic_write(0, 0x7148, (uint8_t)((v & 1) | (reason << 1)));
	if (rc)
		return rc;
	if (!hk_read(apid, 0x7148, &v))
		return -6;
	*after = v;
	return v == (uint8_t)((*before & 1) | (reason << 1)) ? 0 : -7;
}
