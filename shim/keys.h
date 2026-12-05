#pragma once
#include <stdint.h>

#define KEY_POWER	1
#define KEY_VOLDOWN	2
#define KEY_VOLUP	4

/* Find the PMIC channels; returns nonzero if at least one key is readable. */
int keys_init(void);
/* Bitmask of keys held right now (KEY_*); unreadable keys read as up. */
unsigned keys_read(void);
