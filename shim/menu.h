#pragma once
#include <stdint.h>

/* Nonzero if tools/mkchooser.py embedded an Android kernel (boot menu image). */
int menu_present(void);
/* Show the boot menu. Returns only when iOS was chosen. */
void menu_run(uintptr_t dtb);
