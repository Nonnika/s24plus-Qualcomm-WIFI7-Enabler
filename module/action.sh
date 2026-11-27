# s24plus-wifi7: KernelSU Action button.
# Applies Wi-Fi 7 runtime config/overlays and tails progress up to 180 s.
MODDIR=${0%/*}
V=/data/adb/s24wifi7
L=$V/wifi7.log
unset ASH_STANDALONE

echo "Starting S24+ Wi-Fi 7 Enabler..."
echo "Wi-Fi will drop briefly (~15-20 s) while reloading the driver."
echo

out=$(/system/bin/sh "$MODDIR/wifi7.sh" start apply 2>&1); rc=$?
case $rc in
  0) ;;
  3) echo "$out"; echo "Following active run instead:" ;;
  *) echo "$out"; exit 1 ;;
esac

shown=0
end=$(( $(date +%s) + 180 ))
while [ "$(date +%s)" -lt "$end" ]; do
  sleep 2
  [ -f "$L" ] || continue
  n=$(grep -c '' "$L")
  [ "$n" -lt "$shown" ] && shown=0
  [ "$n" -gt "$shown" ] || continue
  sed -n "$((shown + 1)),${n}p" "$L" | sed 's/^[0-9.]* //'
  shown=$n
  if grep -q '^[0-9.]* DONE$' "$L"; then
    echo
    echo "Done. Check Settings -> Wi-Fi or run 'cmd wifi status'."
    exit 0
  fi
  if grep -q '^[0-9.]* FAILED:' "$L"; then
    echo
    echo "Stopped at the error above. Stock Wi-Fi was restored (or reboot to reset)."
    exit 1
  fi
done

echo
echo "Still running after 180 s. Check $L or open the module WebUI."
