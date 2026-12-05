/*
 * Boot menu drawing: dark gradient page, rounded cards, anti-aliased Noto Sans
 * (aafont.h, 4 bits/pixel). Pure framebuffer code on con_fb, so the same file
 * builds into the shim (MMU off, Device memory: aligned 32-bit writes only)
 * and into the host preview (host_menu.c).
 *
 * Nothing reads the framebuffer back: blending is against colours we know
 * (the page gradient at that row, or the card underneath).
 */
#include <stdint.h>
#include "console.h"
#include "menuui.h"
#include "aafont.h"

/* palette */
#define C_BG_TOP	0x141925U
#define C_BG_BOT	0x07080bU
#define C_ACCENT	0x5b8cffU
#define C_CARD		0x191d26U
#define C_CARD_SEL	0x1f2b45U
#define C_TEXT		0xf2f4f8U
#define C_TEXT2		0x8b93a3U
#define C_TEXT3		0x4a5060U
#define C_TRACK		0x232835U
#define C_PILL		0x252b38U
#define BG_PAGE		0xffffffffU	/* "colour" meaning: the page gradient */
#define BG_KEEP		0xfffffffeU	/* rrect only: skip uncovered pixels */

/* layout (1220 x 2712 portrait) */
#define CARD_X		70
#define CARD_W		(FB_W - 2 * CARD_X)
#define CARD_H		190
#define CARD_R		48
#define CARD_GAP	28
#define HEAD_Y		540
#define CARD_Y0		(HEAD_Y + 360)
#define BORDER		4
#define ICON_D		116
#define FOOT_Y		(CARD_Y0 + MENU_NITEMS * (CARD_H + CARD_GAP) + 40)
#define BAR_W		560
#define BAR_H		12

static inline uint32_t argb(uint32_t rgb) { return 0xff000000U | rgb; }

static uint32_t bg_at(int y)
{
	uint32_t t = (uint32_t)(y < 0 ? 0 : y >= FB_H ? FB_H - 1 : y) * 256 / FB_H;
	uint32_t c = 0;
	for (int s = 0; s < 24; s += 8) {
		uint32_t a = (C_BG_TOP >> s) & 0xff, b = (C_BG_BOT >> s) & 0xff;
		c |= ((a * (256 - t) + b * t) >> 8) << s;
	}
	return c;
}

/* fg over bg with coverage a/n */
static uint32_t mix(uint32_t fg, uint32_t bg, uint32_t a, uint32_t n)
{
	uint32_t c = 0;
	for (int s = 0; s < 24; s += 8) {
		uint32_t f = (fg >> s) & 0xff, b = (bg >> s) & 0xff;
		c |= ((f * a + b * (n - a)) / n) << s;
	}
	return c;
}

static inline void put(int x, int y, uint32_t rgb)
{
	if ((unsigned)x < FB_W && (unsigned)y < FB_H)
		con_fb[y * (FB_STRIDE / 4) + x] = argb(rgb);
}

static inline uint32_t under(uint32_t bg, int y)
{
	return bg == BG_PAGE ? bg_at(y) : bg == BG_KEEP ? C_ACCENT : bg;
}

static void page(int y0, int y1)
{
	for (int y = y0; y < y1 && y < FB_H; y++) {
		uint32_t c = argb(bg_at(y));
		volatile uint32_t *line = con_fb + y * (FB_STRIDE / 4);
		for (int x = 0; x < FB_W; x++)
			line[x] = c;
	}
}

/* Rounded rectangle, corners anti-aliased with 4x4 supersampling. */
/* bg == BG_KEEP: leave uncovered corner pixels alone (inner shape of a border, blended against C_ACCENT) */
static void rrect(int x, int y, int w, int h, int r, uint32_t fg, uint32_t bg)
{
	if (2 * r > h)
		r = h / 2;
	if (2 * r > w)
		r = w / 2;
	for (int py = y; py < y + h; py++) {
		uint32_t b = under(bg, py);
		int cy = py < y + r ? y + r : py >= y + h - r ? y + h - r : -1;
		for (int px = x; px < x + w; px++) {
			int cx = px < x + r ? x + r : px >= x + w - r ? x + w - r : -1;
			if (cy < 0 || cx < 0) {
				put(px, py, fg);
				continue;
			}
			/* corner: distance of 16 sub-samples from the corner centre */
			int cov = 0;
			for (int sy = 0; sy < 4; sy++)
				for (int sx = 0; sx < 4; sx++) {
					/* sample at pixel + (2s+1)/8, in eighths of a pixel */
					int dx = (px - cx) * 8 + sx * 2 + 1, dy = (py - cy) * 8 + sy * 2 + 1;
					if (dx * dx + dy * dy <= r * r * 64)
						cov++;
				}
			if (cov == 0 && bg == BG_KEEP)
				continue;
			put(px, py, cov == 16 ? fg : cov == 0 ? b : mix(fg, b, cov, 16));
		}
	}
}

static int text_w(int f, const char *s, int track)
{
	int w = 0;
	for (; *s; s++) {
		int c = (unsigned char)*s;
		if (c < 0x20 || c > 0x7e)
			c = '?';
		w += aafonts[f].g[c - 0x20].adv + track;
	}
	return w - (w ? track : 0);
}

/* Text with its cell's top at y; returns the x after it. */
static int text(int f, int x, int y, const char *s, uint32_t fg, uint32_t bg, int track)
{
	const struct aafont *ft = &aafonts[f];
	for (; *s; s++) {
		int c = (unsigned char)*s;
		if (c < 0x20 || c > 0x7e)
			c = '?';
		const struct aaglyph *g = &ft->g[c - 0x20];
		const uint8_t *d = aafont_data + g->off;
		int stride = (g->w + 1) / 2;
		for (int gy = 0; gy < ft->h; gy++) {
			uint32_t b = under(bg, y + gy);
			for (int gx = 0; gx < g->w; gx++) {
				uint8_t v = d[gy * stride + gx / 2];
				uint32_t a = gx & 1 ? v & 0xf : v >> 4;
				if (a)
					put(x + g->xoff + gx, y + gy, a == 15 ? fg : mix(fg, b, a, 15));
			}
		}
		x += g->adv + track;
	}
	return x;
}

static void text_c(int f, int y, const char *s, uint32_t fg, uint32_t bg, int track)
{
	text(f, (FB_W - text_w(f, s, track)) / 2, y, s, fg, bg, track);
}

static const char *item_name(int i)
{
	switch (i) {
	case MENU_ANDROID: return "Android";
	case MENU_IOS: return "iOS";
	case MENU_RECOVERY: return "Recovery";
	case MENU_FASTBOOT: return "Fastboot";
	default: return "Power off";
	}
}

static const char *item_sub(int i)
{
	switch (i) {
	case MENU_ANDROID: return "Default system";
	case MENU_IOS: return "iOS 16, experimental";
	case MENU_RECOVERY: return "Android recovery";
	case MENU_FASTBOOT: return "Bootloader and flashing";
	default: return "Shut the phone down";
	}
}

static uint32_t item_color(int i)
{
	switch (i) {
	case MENU_ANDROID: return 0x3ddc84U;
	case MENU_IOS: return 0xe6e8eeU;
	case MENU_RECOVERY: return 0xb69cffU;
	case MENU_FASTBOOT: return 0xffb454U;
	default: return 0xff6b6bU;
	}
}

/* Icon glyph (aaicons, same order as the menu) centred at cx, cy. */
static void icon(int i, int cx, int cy, uint32_t fg, uint32_t bg)
{
	const struct aaicon *ic = &aaicons[i];
	const uint8_t *d = aafont_data + ic->off;
	int stride = (ic->w + 1) / 2, x0 = cx - ic->w / 2, y0 = cy - ic->h / 2;
	for (int gy = 0; gy < ic->h; gy++)
		for (int gx = 0; gx < ic->w; gx++) {
			uint8_t v = d[gy * stride + gx / 2];
			uint32_t a = gx & 1 ? v & 0xf : v >> 4;
			if (a)
				put(x0 + gx, y0 + gy, a == 15 ? fg : mix(fg, bg, a, 15));
		}
}

void ui_page(void)
{
	page(0, FB_H);
	text_c(AA_SMALL, HEAD_Y, "GARNET", C_ACCENT, BG_PAGE, 10);
	text_c(AA_TITLE, HEAD_Y + 62, "Choose a system", C_TEXT, BG_PAGE, 0);
}

static void card(int i, int sel)
{
	int y = CARD_Y0 + i * (CARD_H + CARD_GAP);
	uint32_t fill = sel ? C_CARD_SEL : C_CARD;

	if (sel) {
		rrect(CARD_X, y, CARD_W, CARD_H, CARD_R, C_ACCENT, BG_PAGE);
		rrect(CARD_X + BORDER, y + BORDER, CARD_W - 2 * BORDER, CARD_H - 2 * BORDER,
		      CARD_R - BORDER, fill, BG_KEEP);
	} else {
		rrect(CARD_X, y, CARD_W, CARD_H, CARD_R, fill, BG_PAGE);
	}
	/* icon: tinted circle, glyph in the item colour */
	int ix = CARD_X + 40, iy = y + (CARD_H - ICON_D) / 2;
	uint32_t ic = item_color(i), tint = mix(ic, fill, sel ? 60 : 44, 256);
	rrect(ix, iy, ICON_D, ICON_D, ICON_D / 2, tint, fill);
	icon(i, ix + ICON_D / 2, iy + ICON_D / 2, ic, tint);
	/* name + subtitle */
	int tx = ix + ICON_D + 40;
	text(AA_ITEM, tx, y + 20, item_name(i), C_TEXT, fill, 0);
	text(AA_SMALL, tx + 2, y + 20 + 84, item_sub(i), sel ? 0xb4c3e6U : C_TEXT2, fill, 0);
	/* chevron */
	text(AA_ITEM, CARD_X + CARD_W - 76, y + (CARD_H - aafonts[AA_ITEM].h) / 2 - 2, ">",
	     sel ? C_ACCENT : C_TEXT3, fill, 0);
}

void ui_items(int sel)
{
	for (int i = 0; i < MENU_NITEMS; i++)
		card(i, i == sel);
}

void ui_select(int old, int sel)
{
	card(old, 0);
	card(sel, 1);
}

static void foot_clear(void)
{
	page(FOOT_Y, FOOT_Y + 140);
}

static int last_s = -2;

void ui_countdown(int ms_left, int total_ms)
{
	int bx = (FB_W - BAR_W) / 2, by = FOOT_Y + 80;

	if (ms_left < 0) {	/* a key was pressed: key hints instead */
		if (last_s == -1)
			return;
		last_s = -1;
		foot_clear();
		const char *k1 = "Vol + / -", *k2 = "Power";
		int pw1 = text_w(AA_SMALL, k1, 0) + 48, pw2 = text_w(AA_SMALL, k2, 0) + 48;
		int gap = 22, sep = 70;
		int w = pw1 + gap + text_w(AA_SMALL, "move", 0) + sep + pw2 + gap + text_w(AA_SMALL, "select", 0);
		int x = (FB_W - w) / 2, y = FOOT_Y + 20, ph = aafonts[AA_SMALL].h + 16;
		rrect(x, y, pw1, ph, ph / 2, C_PILL, BG_PAGE);
		text(AA_SMALL, x + 24, y + 8, k1, C_TEXT, C_PILL, 0);
		x = text(AA_SMALL, x + pw1 + gap, y + 8, "move", C_TEXT2, BG_PAGE, 0) + sep;
		rrect(x, y, pw2, ph, ph / 2, C_PILL, BG_PAGE);
		text(AA_SMALL, x + 24, y + 8, k2, C_TEXT, C_PILL, 0);
		text(AA_SMALL, x + pw2 + gap, y + 8, "select", C_TEXT2, BG_PAGE, 0);
		return;
	}
	int s = (ms_left + 999) / 1000;
	if (s != last_s) {
		char t[] = "Starting Android in 5 s";
		t[20] = (char)('0' + (s > 9 ? 9 : s));
		if (last_s < 0)
			foot_clear();
		else
			page(FOOT_Y, FOOT_Y + aafonts[AA_SMALL].h + 4);
		text_c(AA_SMALL, FOOT_Y, t, C_TEXT2, BG_PAGE, 0);
		last_s = s;
	}
	int fill = total_ms > 0 ? (int)((int64_t)BAR_W * ms_left / total_ms) : 0;
	rrect(bx, by, BAR_W, BAR_H, BAR_H / 2, C_TRACK, BG_PAGE);
	if (fill >= BAR_H)
		rrect(bx, by, fill, BAR_H, BAR_H / 2, C_ACCENT, C_TRACK);
}

void ui_status(const char *s, int error)
{
	last_s = -2;
	foot_clear();
	text_c(AA_SMALL, FOOT_Y + 20, s, error ? 0xff6b6bU : C_TEXT, BG_PAGE, 0);
}

static void hex9(char *p, uint64_t v)
{
	for (int i = 0; i < 9; i++)
		p[i] = "0123456789ABCDEF"[(v >> (4 * (8 - i))) & 0xf];
}

void ui_debug(uint64_t img, uint64_t dtb, uint64_t rs, uint64_t re)
{
	char s[] = "img ......... dtb ......... rd .........-.........";
	hex9(s + 4, img);
	hex9(s + 18, dtb);
	hex9(s + 31, rs);
	hex9(s + 41, re);
	text_c(AA_SMALL, FB_H - 130, s, C_TEXT3, BG_PAGE, 0);
}

void ui_debug_line(const char *s)
{
	page(FB_H - 140, FB_H - 60);
	text_c(AA_SMALL, FB_H - 130, s, C_TEXT2, BG_PAGE, 0);
}

void ui_black(void)
{
	for (int y = 0; y < FB_H; y++) {
		volatile uint32_t *line = con_fb + y * (FB_STRIDE / 4);
		for (int x = 0; x < FB_W; x++)
			line[x] = 0xff000000U;
	}
}
