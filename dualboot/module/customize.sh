#!/system/bin/sh
[ "$(getprop ro.product.device)" = garnet ] || [ "$(getprop ro.product.vendor.device)" = garnet ] || \
	abort "This module is for the Redmi Note 13 Pro 5G / POCO X6 5G (garnet) only"
set_perm "$MODPATH/slotswitch" 0 0 0755
set_perm "$MODPATH/reboot-ios.sh" 0 0 0755
set_perm "$MODPATH/system/bin/reboot-ios" 0 0 0755
