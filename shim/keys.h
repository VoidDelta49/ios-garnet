#pragma once
#include <stdint.h>

#define KEY_POWER	1
#define KEY_VOLDOWN	2
#define KEY_VOLUP	4

/* Find the PMIC channels; returns nonzero if at least one key is readable. */
int keys_init(void);
/* Bitmask of keys held right now (KEY_*); unreadable keys read as up. */
unsigned keys_read(void);

/* PMK8350 SDAM restart reason (qcom-reboot-reason values) */
#define REBOOT_RECOVERY		0x01
#define REBOOT_BOOTLOADER	0x02
/* Set it for the next boot; 0 = written and read back, < 0 = not written/verified. */
int pmic_reboot_reason(uint8_t reason, uint8_t *before, uint8_t *after);
