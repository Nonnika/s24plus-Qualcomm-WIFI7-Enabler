# s24plus-wifi7: KernelSU install-time script (BusyBox ash).
# Changes nothing on any system/vendor partition; stores runtime state in /data/adb/s24wifi7.

V=/data/adb/s24wifi7

model=$(getprop ro.product.model)
platform=$(getprop ro.board.platform)
hardware=$(getprop ro.hardware)
build=$(getprop ro.build.PDA)
csc=$(getprop ro.csc.sales_code)
android=$(getprop ro.build.version.release)
kern=$(uname -r)

ui_print "- Phone: $model, platform $platform ($hardware), firmware $build ($csc), Android $android"
ui_print "- Kernel: $kern"

case "$model" in
  SM-S926*) ;;
  *) abort "! This module is for the Galaxy S24+ (SM-S926*), not $model" ;;
esac

case "$platform:$hardware" in
  *s5e9945*|*exynos*|*S5E9945*)
    abort "! Exynos 2400 ($platform / $hardware) does not use Qualcomm FastConnect 7800; only Snapdragon 8 Gen 3 S24+ (SM-S9260/U/U1/W) is supported."
    ;;
esac

if [ -n "$platform" ] && [ "$platform" != "pineapple" ]; then
  ui_print "! Warning: expected ro.board.platform=pineapple (Snapdragon 8 Gen 3), got $platform"
fi

set_perm_recursive "$MODPATH" 0 0 0755 0644
for f in wifi7.sh service.sh action.sh uninstall.sh; do
  [ -f "$MODPATH/$f" ] && set_perm "$MODPATH/$f" 0 0 0755
done

mkdir -p "$V" "$V/payload/wifi7"

if [ -s "$V/choices" ]; then
  ui_print "- Saved choices kept: $(cat "$V/choices")"
  [ -f "$V/autostart" ] && ui_print "- Apply at every boot is on"
fi

ui_print "- Zero partition writes: reboot always restores stock."
ui_print "- Next steps:"
ui_print "  1. Reboot (DFRoot will re-load KernelSU on boot if Start at Boot is on)."
ui_print "  2. Run read-only inspection first: su -c 'sh /data/adb/modules/s24plus_wifi7/wifi7.sh inspect'"
ui_print "  3. Open KernelSU -> Modules -> S24+ Wi-Fi 7 Enabler (page icon or Action button) to enable."
