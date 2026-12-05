/* Render the boot menu on the host: ./out/host_menu -> out/menu-*.ppm */
#include <stdio.h>
#include "console.h"
#include "menuui.h"

static uint32_t host_fb[FB_H * FB_STRIDE / 4];

static void save(const char *path)
{
	FILE *f = fopen(path, "wb");
	fprintf(f, "P6 %d %d 255\n", FB_W, FB_H);
	for (int i = 0; i < FB_W * FB_H; i++) {
		unsigned char px[3] = { host_fb[i] >> 16, host_fb[i] >> 8, host_fb[i] };
		fwrite(px, 1, 3, f);
	}
	fclose(f);
}

int main(void)
{
	con_fb = host_fb;
	ui_page();
	ui_items(MENU_ANDROID);
	ui_countdown(3400, 5000);
	ui_debug(0xa8000000, 0xb5f00000, 0xb6d6e000, 0xb7ffef78);
	save("out/menu-countdown.ppm");
	ui_items(MENU_IOS);
	ui_countdown(-1, 5000);
	save("out/menu-keys.ppm");
	ui_status("Starting iOS", 0);
	save("out/menu-start.ppm");
	return 0;
}
