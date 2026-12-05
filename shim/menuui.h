#pragma once
#include <stdint.h>

/* order must match the icons in aafont.h (gen_aafont.py ICONS) */
enum { MENU_ANDROID, MENU_IOS, MENU_RECOVERY, MENU_FASTBOOT, MENU_OFF, MENU_NITEMS };

void ui_page(void);				/* background, header, title */
void ui_items(int sel);				/* all cards */
void ui_select(int old, int sel);		/* redraw the two cards that changed */
void ui_countdown(int ms_left, int total_ms);	/* text + bar; ms_left < 0: key hints */
void ui_status(const char *s, int error);	/* replaces the footer */
void ui_debug(uint64_t img, uint64_t dtb, uint64_t rs, uint64_t re);
void ui_debug_line(const char *s);		/* replaces the bottom debug line */
void ui_black(void);
