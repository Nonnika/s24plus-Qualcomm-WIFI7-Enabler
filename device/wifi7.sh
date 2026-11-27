#!/system/bin/sh
# s24plus-wifi7: Runtime Wi-Fi 7 (802.11be / MLO) enabler for temporary-rooted Snapdragon Galaxy S24+ (SM-S926*).
# Modeled on s23-ultra-tweaks (zero partition writes; reboot always restores stock).
#
# Commands:
#   inspect [--save]   Read-only inspection of S24+ Wi-Fi hardware, driver, ini, supplicant, and status
#   start [apply|revert]
#                      Run apply/revert detached in init's mount namespace and root cgroup
#   apply              Apply bdwlan.elf* + WCNSS_qcom_cfg.ini MLO/11be binds (+ optional wpa_supplicant) and reload driver
#   revert             Unmount module overlays/binds, reload stock driver, and restore settings
#   probe              Single-line JSON for WebUI
#   status             Human-readable status
#   autostart [on|off] Enable/disable automatic re-apply at every boot
#   boot               (internal) Boot-time apply with fail-safe sentinel
#   wifi7page          Open Samsung's hidden "Wi-Fi 7 mode" Connectivity Labs settings fragment
#   cleanup            (internal) Post-uninstall state cleanup

unset ASH_STANDALONE
export PATH=/system/bin:/system/xbin:/vendor/bin:$PATH

D=$(cd "$(dirname "$0")" && pwd)
V=${S24W7_STATE:-/data/adb/s24wifi7}
# Read-only subcommands must not create anything.
case "$1" in inspect|probe|status|wifi7page|"") ;; *) mkdir -p "$V" ;; esac
L=$V/wifi7.log
HIST=/dev/s24wifi7.history
LY=$V/layers/$(cat /proc/sys/kernel/random/boot_id)
PL=$V/payload/wifi7
LOCK=/dev/s24wifi7_apply.lock
FF=/system/etc/floating_feature.xml
FW_DIR=/vendor/firmware/kiwi
WPAS=/vendor/bin/hw/wpa_supplicant
MLO_LIB_NAME=android.hardware.wifi.supplicant-V2-ndk.so
MLO_OV_NAME=s24w7_mlolib

ly_init() { [ -d "$LY" ] || { rm -rf "$V/layers"; mkdir -p "$LY"; }; }
log() {
  m="$(cut -d' ' -f1 /proc/uptime) $*"
  echo "$m" >> "$L"
  echo "$m" >> "$HIST" 2>/dev/null
  echo "s24wifi7: $*" > /dev/kmsg 2>/dev/null
  sync
}
# Once apply has taken Wi-Fi down (ROLLBACK=1), any failure first puts everything back to stock.
# "FAILED:" is logged last, after the rollback, because action.sh/WebUI stop watching at that line.
fail() {
  if [ "${ROLLBACK:-0}" = 1 ]; then
    ROLLBACK=0
    log "error: $*"
    log "rolling back to stock"
    rollback
    log "FAILED: $* (rolled back to stock)"
  else
    log "FAILED: $*"
  fi
  exit 1
}
wait_for() { n=$1; shift; while [ "$n" -gt 0 ]; do "$@" && return 0; n=$((n - 1)); sleep 1; done; return 1; }
mounted() { mount | grep -q " $1 type $2"; }
bound() { mount | grep -q " $1 "; }
md5() { md5sum "$1" 2>/dev/null | cut -d' ' -f1; }
# True only if our own overlay (source name $MLO_OV_NAME) is the mount on /vendor/lib64.
mlo_ov_mounted() {
  awk -v n="$MLO_OV_NAME" '$1 == n && $2 == "/vendor/lib64" && $3 == "overlay" { f = 1 } END { exit !f }' /proc/mounts
}
to_root_cgroup() { echo $$ > /sys/fs/cgroup/cgroup.procs 2>/dev/null; }

lock_alive() {
  lp=$(cat "$LOCK/pid" 2>/dev/null)
  [ -n "$lp" ] && kill -0 "$lp" 2>/dev/null
}
take_lock() {
  if ! mkdir "$LOCK" 2>/dev/null; then
    lock_alive && return 1
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null || return 1
  fi
  echo $$ > "$LOCK/pid"
}

# pbind <source on /data> <target> <SELinux type> [exec]
# Bind mounts from /data inherit nosuid; BusyBox remounts suid for executables so SELinux transitions work.
pbind() {
  if [ -n "$4" ]; then chmod 755 "$1"; else chmod 644 "$1"; fi
  chcon "u:object_r:$3:s0" "$1" || fail "chcon $1"
  mount -o bind,ro "$1" "$2" || fail "bind $2"
  [ -n "$4" ] || return 0
  for bb in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox; do
    if [ -x "$bb" ]; then
      "$bb" mount -o remount,bind,ro,suid "$2"
      break
    fi
  done
  if grep " $2 " /proc/mounts | grep -q nosuid; then
    umount "$2" 2>/dev/null
    fail "couldn't clear nosuid on $2"
  fi
  return 0
}

# Preserve existing sub-mounts under a directory before placing an overlay on it.
keep_mounts() {
  K=/dev/s24wifi7_keep
  rm -rf "$K"
  mkdir -p "$K"
  i=0
  awk -v p="$1/" 'index($2, p) == 1 && $2 !~ /\\/ && !seen[$2]++ {print $2}' /proc/mounts > /dev/s24wifi7_keep.list
  while read -r km; do
    [ -n "$km" ] || continue
    i=$((i + 1))
    if [ -d "$km" ]; then mkdir -p "$K/$i"; else : > "$K/$i"; fi
    mount --bind "$km" "$K/$i" || fail "keep $km"
  done < /dev/s24wifi7_keep.list
}
keep_restore() {
  K=/dev/s24wifi7_keep
  [ -f /dev/s24wifi7_keep.list ] || return 0
  i=0
  while read -r km; do
    [ -n "$km" ] || continue
    i=$((i + 1))
    mount --bind "$K/$i" "$km" || fail "restore $km"
    umount "$K/$i" 2>/dev/null
  done < /dev/s24wifi7_keep.list
  rm -rf "$K" /dev/s24wifi7_keep.list
}

# ---------- Platform & Hardware Gating ----------
phone_facts() {
  model=$(getprop ro.product.model)
  platform=$(getprop ro.board.platform)
  hardware=$(getprop ro.hardware)
  build=$(getprop ro.build.PDA)
  csc=$(getprop ro.csc.sales_code)
  android=$(getprop ro.build.version.release)
  kern=$(uname -r)
}

why_not() {
  case "$model" in
    SM-S926*) ;;
    *) echo "needs Galaxy S24+ (SM-S926*), not $model"; return ;;
  esac
  case "$platform:$hardware" in
    *s5e9945*|*exynos*|*S5E9945*)
      echo "Exynos 2400 ($platform) lacks Qualcomm WCN7851; only Snapdragon S24+ is supported"; return ;;
  esac
  detect_wifi
  [ -n "$INI" ] && [ -f "$INI" ] || { echo "WCNSS_qcom_cfg.ini not found under /vendor/etc/wifi"; return; }
  [ -n "$STOCK_KO" ] && [ -f "$STOCK_KO" ] || { echo "Qualcomm WLAN kernel module (.ko) not found in /vendor_dlkm or /vendor"; return; }
  has_bdf=0
  for f in "$FW_DIR"/bdwlan.elf*; do
    [ -f "$f" ] && { has_bdf=1; break; }
  done
  [ "$has_bdf" = 1 ] || { echo "bdwlan.elf* not found under $FW_DIR"; return; }
}

# Dynamically resolve S24+ Qualcomm module, .ko path, WCNSS_qcom_cfg.ini, wonder.ko, and HAL service names.
detect_wifi() {
  WIFI_MOD=$(awk '$1 == "kiwi_v2" || $1 ~ /^qca_cld3_/ || $1 == "wlan" { print $1; exit }' /proc/modules 2>/dev/null)
  STOCK_KO=""
  for dir in /vendor_dlkm/lib/modules /vendor/lib/modules; do
    [ -d "$dir" ] || continue
    if [ -n "$WIFI_MOD" ]; then
      for cand in "$dir/qca_cld3_${WIFI_MOD}.ko" "$dir/${WIFI_MOD}.ko"; do
        [ -f "$cand" ] && { STOCK_KO="$cand"; break; }
      done
    fi
    [ -n "$STOCK_KO" ] && break
    for cand in "$dir/qca_cld3_kiwi_v2.ko" "$dir"/qca_cld3_*.ko "$dir"/*kiwi*.ko "$dir/wlan.ko"; do
      [ -f "$cand" ] && { STOCK_KO="$cand"; break; }
    done
    [ -n "$STOCK_KO" ] && break
  done
  if [ -z "$WIFI_MOD" ] && [ -n "$STOCK_KO" ]; then
    b=${STOCK_KO##*/}; b=${b%.ko}
    case "$b" in
      qca_cld3_*) WIFI_MOD=${b#qca_cld3_} ;;
      *) WIFI_MOD=$b ;;
    esac
  fi

  WONDER_KO=""
  for dir in /vendor_dlkm/lib/modules /vendor/lib/modules; do
    [ -f "$dir/wonder.ko" ] && { WONDER_KO="$dir/wonder.ko"; break; }
  done

  INI=""
  for cand in /vendor/etc/wifi/kiwi_v2/WCNSS_qcom_cfg.ini /vendor/etc/wifi/WCNSS_qcom_cfg.ini; do
    [ -f "$cand" ] && { INI="$cand"; break; }
  done
  if [ -z "$INI" ] && [ -d /vendor/etc/wifi ]; then
    INI=$(find /vendor/etc/wifi -maxdepth 3 -name 'WCNSS_qcom_cfg.ini' 2>/dev/null | head -n 1)
  fi

  WIFI_HALS=$(getprop | grep -E '^\[init\.svc\.(vendor\.wifi_hal|android\.hardware\.wifi)' | grep '\[running\]$' | sed 's/^\[init\.svc\.//; s/\]:.*//' | tr '\n' ' ')
  if [ -z "$WIFI_HALS" ]; then
    # Fallback to previously recorded HAL names, standard property names, or live process names (Android 16 hides some init.svc.* props)
    if [ -s "$LY/wifi_hals" ]; then
      WIFI_HALS=$(cat "$LY/wifi_hals")
    else
      for svc in vendor.wifi_hal_ext vendor.wifi_hal_legacy android.hardware.wifi-service; do
        [ -n "$(getprop "init.svc.$svc")" ] && WIFI_HALS="$WIFI_HALS $svc"
      done
      if [ -z "$WIFI_HALS" ]; then
        pidof vendor.samsung.hardware.wifi-service >/dev/null 2>&1 && WIFI_HALS="$WIFI_HALS vendor.wifi_hal_ext"
        pidof android.hardware.wifi-service >/dev/null 2>&1 && WIFI_HALS="$WIFI_HALS vendor.wifi_hal_legacy"
      fi
    fi
  fi
  if [ -n "$WIFI_HALS" ] && [ "${REC_HALS:-0}" = 1 ]; then
    ly_init
    echo "$WIFI_HALS" > "$LY/wifi_hals"
  fi
}

# ---------- Wi-Fi Teardown & Bring-Up ----------
wlan_up() { [ -e /sys/class/net/wlan0 ] && [ $(( $(cat /sys/class/net/wlan0/flags 2>/dev/null || echo 0) & 1 )) = 1 ]; }
hostapd_stopped() { [ "$(getprop init.svc.hostapd)" != running ]; }
wifi_off() { cmd wifi status 2>/dev/null | grep -q "Wifi is disabled"; }
sup_stopped() { [ "$(getprop init.svc.wpa_supplicant)" != running ] && ! pidof wpa_supplicant >/dev/null 2>&1; }
hals_stopped() {
  for svc in $WIFI_HALS; do
    [ "$(getprop "init.svc.$svc")" = running ] && return 1
    case "$svc" in
      vendor.wifi_hal_ext) pidof vendor.samsung.hardware.wifi-service >/dev/null 2>&1 && return 1 ;;
      vendor.wifi_hal_legacy) pidof android.hardware.wifi-service >/dev/null 2>&1 && return 1 ;;
      android.hardware.wifi-service) pidof android.hardware.wifi-service >/dev/null 2>&1 && return 1 ;;
    esac
  done
  return 0
}
connected() { cmd wifi status 2>/dev/null | grep -q "Supplicant state: COMPLETED"; }

wifi_down() {
  # Samsung re-enables Wi-Fi ~0.4 s after hotspot stops; stop SoftAP and wait first.
  if [ "$(getprop init.svc.hostapd)" = running ]; then
    cmd wifi stop-softap >/dev/null 2>&1
    wait_for 15 hostapd_stopped || log "hotspot did not stop cleanly"
    sleep 5
  fi
  cmd wifi set-scan-always-available disabled >/dev/null 2>&1
  for _ in 1 2 3; do
    cmd wifi set-wifi-enabled disabled >/dev/null 2>&1
    wait_for 10 wifi_off && sleep 4 && wifi_off && break
  done
  wifi_off || {
    cmd wifi set-wifi-enabled enabled >/dev/null 2>&1
    cmd wifi set-scan-always-available enabled >/dev/null 2>&1
    fail "Wi-Fi keeps turning itself back on"
  }
  wait_for 20 sup_stopped || log "wpa_supplicant still running after Wi-Fi off"
  stop wpa_supplicant >/dev/null 2>&1
  for svc in $WIFI_HALS; do
    stop "$svc" >/dev/null 2>&1
  done
  wait_for 20 hals_stopped || log "Wi-Fi HAL did not fully stop ($WIFI_HALS)"
  if [ -d /sys/module/wonder ]; then
    ly_init
    : > "$LY/had_wonder"
    rmmod wonder 2>/dev/null || log "warning: could not unload wonder before $WIFI_MOD"
  fi
  if [ -n "$WIFI_MOD" ] && [ -d "/sys/module/$WIFI_MOD" ]; then
    rmmod "$WIFI_MOD" || { back_to_stock_driver; wifi_up; fail "could not unload stock Wi-Fi module ($WIFI_MOD)"; }
  fi
}

wifi_up() {
  for svc in $WIFI_HALS; do
    start "$svc" >/dev/null 2>&1
  done
  start wpa_supplicant >/dev/null 2>&1
  cmd wifi set-wifi-enabled enabled >/dev/null 2>&1
  wait_for 45 wlan_up && log "Wi-Fi back on" || log "Wi-Fi did not come back by itself"
  cmd wifi set-scan-always-available enabled >/dev/null 2>&1
}

unmount_wifi_binds() {
  [ -n "$INI" ] && while bound "$INI"; do umount "$INI" 2>/dev/null || break; done
  for f in "$FW_DIR"/bdwlan.elf*; do
    [ -f "$f" ] && while bound "$f"; do umount "$f" 2>/dev/null || break; done
  done
  while bound "$WPAS"; do umount "$WPAS" 2>/dev/null || break; done
  while bound "/vendor/lib64/$MLO_LIB_NAME"; do umount "/vendor/lib64/$MLO_LIB_NAME" 2>/dev/null || break; done
  mlo_ov_mounted && umount /vendor/lib64 2>/dev/null
  while bound "$FF"; do umount "$FF" 2>/dev/null || break; done
}

# Undo a partial apply: binds, overlay, leftover keep_mounts copies, driver, Wi-Fi, setting.
rollback() {
  ff_was_bound=0
  bound "$FF" && ff_was_bound=1
  unmount_wifi_binds
  # Lazy unmount if sub-mounts copied back onto our overlay keep it busy; the stock tree underneath is intact.
  mlo_ov_mounted && umount -l /vendor/lib64 2>/dev/null
  if [ -f /dev/s24wifi7_keep.list ]; then
    for k in /dev/s24wifi7_keep/*; do
      [ -e "$k" ] && umount "$k" 2>/dev/null
    done
    rm -rf /dev/s24wifi7_keep /dev/s24wifi7_keep.list
  fi
  back_to_stock_driver
  if ! wlan_up || ! cmd wifi status 2>/dev/null | grep -q "Wifi is enabled"; then
    wifi_up
  fi
  restore_wifi7_setting
  [ "$ff_was_bound" = 1 ] && log "floating_feature override removed; reboot if Samsung features still look changed"
  if [ -n "$INI" ] && bound "$INI" || bound "$WPAS" || mlo_ov_mounted; then
    log "warning: some binds could not be removed; reboot to reset"
  fi
}

load_wifi_driver() {
  [ -n "$STOCK_KO" ] && [ -f "$STOCK_KO" ] || return 1
  if [ -z "$WIFI_MOD" ] || [ ! -d "/sys/module/$WIFI_MOD" ]; then
    insmod "$STOCK_KO" || return 1
  fi
  if [ -f "$LY/had_wonder" ] && [ -n "$WONDER_KO" ] && [ -f "$WONDER_KO" ] && [ ! -d /sys/module/wonder ]; then
    insmod "$WONDER_KO" 2>/dev/null || log "warning: could not reload $WONDER_KO"
  fi
  return 0
}

back_to_stock_driver() {
  if [ -n "$STOCK_KO" ] && [ -f "$STOCK_KO" ]; then
    load_wifi_driver 2>/dev/null || log "warning: insmod $STOCK_KO failed during rollback"
  fi
}

# ---------- Runtime BDF, Config, Supplicant & Settings ----------
# Patch Qualcomm WCN785x BDF files (/vendor/firmware/kiwi/bdwlan.elf*) in /data and bind-mount ro.
# Stock S24+ BDF sets bit 6 (0x40) at BDF offset +0x370 (ELF offset 0x770 = 1904), suppressing WMI_SERVICE_11BE.
# Clearing bit 6 (0x40->0x00) at even ELF offset 1904 requires XORing checksum low byte 0x40a (1034) with 64.
bdf_apply() {
  ly_init
  mkdir -p "$LY/bdf"
  bdf_patched=0
  bdf_stock_ok=0
  for f in "$FW_DIR"/bdwlan.elf*; do
    [ -f "$f" ] || continue
    while bound "$f"; do umount "$f" 2>/dev/null || break; done
    magic=$(od -An -tx1 -j 1040 -N 4 "$f" 2>/dev/null | tr -d ' \n\r\t')
    [ "$magic" = "7f123456" ] || fail "unexpected BDF magic ($magic) in $f"
    cur_val=$(od -An -tu1 -j 1904 -N 1 "$f" 2>/dev/null | tr -d ' \n\r\t')
    [ -n "$cur_val" ] || fail "could not read BDF +0x370 byte in $f"
    if [ $((cur_val & 64)) = 0 ]; then
      bdf_stock_ok=$((bdf_stock_ok + 1))
      continue
    fi
    cur_csum=$(od -An -tu1 -j 1034 -N 1 "$f" 2>/dev/null | tr -d ' \n\r\t')
    [ -n "$cur_csum" ] || fail "could not read BDF checksum byte in $f"
    new_val=$((cur_val ^ 64))
    new_csum=$((cur_csum ^ 64))
    oct_val=$(printf '%03o' "$new_val")
    oct_csum=$(printf '%03o' "$new_csum")
    out="$LY/bdf/${f##*/}"
    cp "$f" "$out" || fail "copy $f"
    printf "\\$oct_val" | dd of="$out" bs=1 seek=1904 count=1 conv=notrunc 2>/dev/null || fail "patch +0x370 $out"
    printf "\\$oct_csum" | dd of="$out" bs=1 seek=1034 count=1 conv=notrunc 2>/dev/null || fail "patch csum $out"
    [ "$(wc -c < "$out")" = "$(wc -c < "$f")" ] || fail "BDF size mismatch for $f"
    post_val=$(od -An -tu1 -j 1904 -N 1 "$out" 2>/dev/null | tr -d ' \n\r\t')
    post_csum=$(od -An -tu1 -j 1034 -N 1 "$out" 2>/dev/null | tr -d ' \n\r\t')
    [ "$post_val" = "$new_val" ] && [ "$post_csum" = "$new_csum" ] || fail "BDF verify failed for $f (val=$post_val csum=$post_csum)"
    lab=$(ls -Z "$f" 2>/dev/null | awk '{print $1}')
    [ -n "$lab" ] || lab="u:object_r:vendor_firmware_file:s0"
    chmod 644 "$out"
    chcon "$lab" "$out" 2>/dev/null || fail "chcon $out"
    mount -o bind,ro "$out" "$f" || fail "bind $f"
    bdf_patched=$((bdf_patched + 1))
  done
  if [ "$bdf_patched" -gt 0 ]; then
    log "bdf: patched & bound $bdf_patched bdwlan.elf* file(s) (+0x370 bit6 cleared, csum fixed)"
  elif [ "$bdf_stock_ok" -gt 0 ]; then
    log "bdf: stock bdwlan.elf* already has +0x370 bit6 cleared"
  else
    fail "no bdwlan.elf* files found under $FW_DIR"
  fi
}

# Patch WCNSS_qcom_cfg.ini in storage and bind-mount ro with original SELinux context.
ini_apply() {
  ly_init
  bound "$INI" && umount "$INI"
  lab=$(ls -Z "$INI" 2>/dev/null | awk '{print $1}')
  [ -n "$lab" ] || lab="u:object_r:vendor_configs_file:s0"
  awk '
    BEGIN {
      want["mlo_support_link_num"] = "2"
      want["mlo_5gl_5gh_mlsr"] = "1"
      want["oem_eht_mlo_crypto_bitmap"] = "0"
      want["epcs_support_enable"] = "1"
    }
    /^[[:space:]]*gEnable11be=0([[:space:]]|$)/ { print "gEnable11be=1"; next }
    /^[[:space:]]*enable_eht=0([[:space:]]|$)/ { print "enable_eht=1"; next }
    {
      for (k in want) {
        if ($0 ~ "^[[:space:]]*" k "=") {
          print k "=" want[k]
          seen[k] = 1
          next
        }
      }
    }
    /^[[:space:]]*END[[:space:]]*$/ {
      has_end = 1
      for (k in want) {
        if (!(k in seen)) { print k "=" want[k]; seen[k] = 1 }
      }
      print $0
      next
    }
    { print $0 }
    END {
      if (!has_end) {
        for (k in want) {
          if (!(k in seen)) print k "=" want[k]
        }
      }
    }
  ' "$INI" > "$LY/WCNSS_qcom_cfg.ini" || fail "awk patch $INI"
  grep -q '^mlo_support_link_num=2' "$LY/WCNSS_qcom_cfg.ini" || fail "mlo_support_link_num missing after patch"
  chmod 644 "$LY/WCNSS_qcom_cfg.ini"
  chcon "$lab" "$LY/WCNSS_qcom_cfg.ini" 2>/dev/null
  mount -o bind,ro "$LY/WCNSS_qcom_cfg.ini" "$INI" || fail "bind $INI"
  log "ini: bound MLO/11be config over $INI"
}

sup_apply() {
  [ -f "$PL/wpa_supplicant" ] || { log "supplicant: using stock $WPAS (no $PL/wpa_supplicant staged)"; return 0; }
  bound "$WPAS" || pbind "$PL/wpa_supplicant" "$WPAS" hal_wifi_supplicant_default_exec exec
  if [ -f "$PL/$MLO_LIB_NAME" ] && [ ! -e "/vendor/lib64/$MLO_LIB_NAME" ]; then
    WL=/dev/s24wifi7_mlolib
    mkdir -p "$WL"
    mounted "$WL" tmpfs || mount -t tmpfs -o mode=755 "$MLO_OV_NAME" "$WL"
    : > "$WL/$MLO_LIB_NAME"
    chmod 644 "$WL/$MLO_LIB_NAME"
    chcon u:object_r:vendor_file:s0 "$WL" "$WL/$MLO_LIB_NAME"
    keep_mounts /vendor/lib64
    mount -t overlay "$MLO_OV_NAME" -o "ro,lowerdir=$WL:/vendor/lib64" /vendor/lib64 || {
      keep_restore
      umount "$WPAS" 2>/dev/null
      fail "overlay /vendor/lib64"
    }
    keep_restore
    pbind "$PL/$MLO_LIB_NAME" "/vendor/lib64/$MLO_LIB_NAME" vendor_file
  fi
  log "supplicant: staged S24 Ultra wpa_supplicant from $PL"
}

sup_check() {
  [ -f "$PL/wpa_supplicant" ] || return 0
  bound "$WPAS" || return 0
  wait_for 60 wlan_up
  wait_for 45 connected
  wpid=$(pidof wpa_supplicant 2>/dev/null | awk '{print $1}')
  if [ "$(getprop init.svc.wpa_supplicant)" = running ] &&
     cmd wifi status 2>/dev/null | grep -q "Wifi is enabled" &&
     [ -n "$wpid" ] &&
     [ "$(md5 "/proc/$wpid/exe")" = "$(md5 "$PL/wpa_supplicant")" ]; then
    log "supplicant: custom wpa_supplicant active ($(cmd wifi status 2>/dev/null | grep -oE 'Wi-Fi standard: [^,]*' | head -1))"
  else
    log "supplicant: warning: Wi-Fi failed with staged wpa_supplicant; reverting to stock"
    cmd wifi set-wifi-enabled disabled >/dev/null 2>&1
    wait_for 15 wifi_off
    wait_for 20 sup_stopped
    bound "$WPAS" && umount "$WPAS" 2>/dev/null
    bound "/vendor/lib64/$MLO_LIB_NAME" && umount "/vendor/lib64/$MLO_LIB_NAME" 2>/dev/null
    mlo_ov_mounted && umount /vendor/lib64 2>/dev/null
    cmd wifi set-wifi-enabled enabled >/dev/null 2>&1
    wait_for 45 wlan_up
  fi
}

enable_wifi7_setting() {
  mkdir -p "$V/undo"
  if [ ! -f "$V/undo/sec_wifi_7_mode_enabled" ]; then
    cur=$(settings get secure sec_wifi_7_mode_enabled 2>/dev/null)
    echo "${cur:-null}" > "$V/undo/sec_wifi_7_mode_enabled"
  fi
  settings put secure sec_wifi_7_mode_enabled 1 >/dev/null 2>&1
  log "settings: sec_wifi_7_mode_enabled=1 (was $(cat "$V/undo/sec_wifi_7_mode_enabled"))"
}

restore_wifi7_setting() {
  [ -f "$V/undo/sec_wifi_7_mode_enabled" ] || return 0
  prev=$(cat "$V/undo/sec_wifi_7_mode_enabled")
  if [ "$prev" = "null" ] || [ -z "$prev" ]; then
    settings delete secure sec_wifi_7_mode_enabled >/dev/null 2>&1
  else
    settings put secure sec_wifi_7_mode_enabled "$prev" >/dev/null 2>&1
  fi
  rm -f "$V/undo/sec_wifi_7_mode_enabled"
}

# Optional floating_feature.xml overrides via $V/extra_ff.conf (TAG=VALUE lines).
# Only runs (and restarts zygote) if $V/extra_ff.conf has non-comment entries.
apply_extra_ff() {
  [ -s "$V/extra_ff.conf" ] || return 1
  grep -vqE '^[[:space:]]*(#|$)' "$V/extra_ff.conf" || return 1
  ly_init
  bound "$FF" && umount "$FF"
  awk -v kvf="$V/extra_ff.conf" '
    BEGIN {
      while ((getline l < kvf) > 0) {
        if (l ~ /^[[:space:]]*(#|$)/) continue
        i = index(l, "=")
        if (i > 1) { k = substr(l, 1, i - 1); val[k] = substr(l, i + 1); ord[++n] = k }
      }
    }
    match($0, /<SEC_FLOATING_FEATURE_[A-Z0-9_]+>/) {
      k = substr($0, RSTART + 22, RLENGTH - 23)
      if (k in val) { $0 = substr($0, 1, RSTART + RLENGTH - 1) val[k] "</SEC_FLOATING_FEATURE_" k ">"; seen[k] = 1 }
    }
    /<\/SecFloatingFeatureSet>/ {
      for (i = 1; i <= n; i++) if (!(ord[i] in seen))
        print "    <SEC_FLOATING_FEATURE_" ord[i] ">" val[ord[i]] "</SEC_FLOATING_FEATURE_" ord[i] ">"
    }
    { print }
  ' "$FF" > "$LY/floating_feature.xml"
  grep -q '</SecFloatingFeatureSet>' "$LY/floating_feature.xml" || fail "floating_feature edit"
  chmod 644 "$LY/floating_feature.xml"
  chcon u:object_r:system_file:s0 "$LY/floating_feature.xml"
  mount -o bind,ro "$LY/floating_feature.xml" "$FF" || fail "bind $FF"
  log "floating_feature: bound custom overrides from $V/extra_ff.conf"
  return 0
}

restart_framework() {
  old=$(pidof system_server 2>/dev/null)
  log "restarting Android framework (zygote) for floating_feature changes (~30 s)"
  setprop ctl.restart zygote
  n=150
  until p=$(pidof system_server 2>/dev/null) && [ -n "$p" ] && [ "$p" != "$old" ] && pm path android >/dev/null 2>&1; do
    n=$((n - 1))
    [ "$n" = 0 ] && fail "framework did not come back"
    sleep 1
  done
  sleep 8
  log "framework back"
}

is_on() {
  detect_wifi
  [ -n "$INI" ] && bound "$INI" || return 1
  bdf_val=$(od -An -tu1 -j 1904 -N 1 "$FW_DIR/bdwlan.elf" 2>/dev/null | tr -d ' \n\r\t')
  [ ! -f "$FW_DIR/bdwlan.elf" ] || bound "$FW_DIR/bdwlan.elf" || [ $(( ${bdf_val:-64} & 64 )) = 0 ]
}

bdf_counts() {
  bdf_tot=0
  bdf_bnd=0
  for f in "$FW_DIR"/bdwlan.elf*; do
    [ -f "$f" ] || continue
    bdf_tot=$((bdf_tot + 1))
    bound "$f" && bdf_bnd=$((bdf_bnd + 1))
  done
}

# ---------- Subcommands ----------
run_inspect() {
  phone_facts
  detect_wifi
  report=$({
    echo "=== S24+ Wi-Fi 7 Read-Only Inspection ==="
    echo "date: $(date '+%Y-%m-%d %H:%M:%S %z')"
    echo "model: $model"
    echo "platform: $platform, hardware: $hardware"
    echo "firmware: $build ($csc)"
    echo "android: $android, kernel: $kern"
    echo "root: $(/data/adb/ksud -V 2>/dev/null || id -u), SELinux: $(getenforce 2>/dev/null)"
    echo
    echo "--- Loaded Wi-Fi Kernel Module & Paths ---"
    echo "detected module: ${WIFI_MOD:-none}"
    echo "stock .ko: ${STOCK_KO:-not found}"
    echo "lsmod (wlan/qca/kiwi/cnss):"
    grep -E '^(kiwi|qca_cld3|wlan|cnss|cfg80211|mac80211)' /proc/modules 2>/dev/null | sed 's/^/  /'
    echo "HAL services: ${WIFI_HALS:-none}"
    echo
    echo "--- Driver Config ($INI) ---"
    if [ -n "$INI" ] && [ -f "$INI" ]; then
      ls -Z "$INI" 2>/dev/null
      echo "relevant keys (mlo|eht|11be|dot11|epcs|wifi7):"
      grep -iE 'mlo|eht|11be|dot11|epcs|wifi7' "$INI" | sed 's/^/  /'
    else
      echo "WCNSS_qcom_cfg.ini not found"
    fi
    echo
    echo "--- wpa_supplicant & AIDL Libs ---"
    if [ -f "$WPAS" ]; then
      ls -lZ "$WPAS" 2>/dev/null
      echo "11be/MLO string hits in stock wpa_supplicant:"
      strings "$WPAS" 2>/dev/null | grep -iE '802\.11be|eht_oper|mlo|multi_link|wifi7' | sort -u | head -n 25 | sed 's/^/  /'
    else
      echo "$WPAS not found"
    fi
    echo "supplicant V2 ndk libs:"
    ls -l /vendor/lib64/android.hardware.wifi.supplicant* /system/lib64/android.hardware.wifi.supplicant* 2>/dev/null | sed 's/^/  /'
    echo "staged optional payload ($PL):"
    ls -l "$PL" 2>/dev/null | sed 's/^/  /'
    echo
    echo "--- Firmware, BDF & Floating Features ---"
    ls -lZ "$FW_DIR"/bdwlan.elf* 2>/dev/null | head -n 16 | sed 's/^/  /'
    for f in "$FW_DIR"/bdwlan.elf*; do
      [ -f "$f" ] || continue
      m=$(od -An -tx1 -j 1040 -N 4 "$f" 2>/dev/null | tr -d ' \n\r\t')
      c=$(od -An -tx1 -j 1034 -N 2 "$f" 2>/dev/null | tr -d ' \n\r\t')
      v=$(od -An -tx1 -j 1904 -N 1 "$f" 2>/dev/null | tr -d ' \n\r\t')
      echo "  ${f##*/}: magic=$m csum=$c +0x370=$v"
    done
    [ -r /sys/wifi/feature ] && echo "/sys/wifi/feature: $(cat /sys/wifi/feature 2>/dev/null)"
    [ -r /sys/wifi/wifiver ] && echo "/sys/wifi/wifiver: $(cat /sys/wifi/wifiver 2>/dev/null)"
    echo "floating_feature.xml Wi-Fi/11be tags:"
    grep -iE 'WIFI.*(7|11BE|MLO|CONCURRENCY|6GHZ)' "$FF" 2>/dev/null | sed 's/^ */  /'
    echo "sec_wifi_7_mode_enabled: $(settings get secure sec_wifi_7_mode_enabled 2>/dev/null)"
    echo
    echo "--- Live Wi-Fi Status ---"
    cmd wifi status 2>/dev/null | head -n 30 | sed 's/^/  /'
    echo "dumpsys wifi (11be/MLO/802.11be):"
    dumpsys wifi 2>/dev/null | grep -iE '11be|mlo|wifi.?7|eht|supportedStandards|maxSupported' | head -n 25 | sed 's/^/  /'
  })
  printf '%s\n' "$report"
  if [ "$1" = "--save" ]; then
    mkdir -p /sdcard/Download
    out="/sdcard/Download/s24plus-wifi7-inspect-$(date +%Y%m%d-%H%M%S).txt"
    printf '%s\n' "$report" > "$out" && echo "Saved to: $out"
  fi
}

case "$1" in
inspect)
  run_inspect "$2"
  ;;
apply)
  [ "$(id -u)" = 0 ] || { echo "needs root" >&2; exit 1; }
  to_root_cgroup
  if [ "${S24W7_LOCKED:-0}" = 1 ] && [ -d "$LOCK" ]; then
    echo $$ > "$LOCK/pid"
  else
    take_lock || { echo "another operation is running (see $L)" >&2; exit 3; }
  fi
  trap 'rm -rf "$LOCK"' EXIT
  : > "$L"
  phone_facts
  log "applying S24+ Wi-Fi 7 on $model ($platform) $build ($csc), Android $android, kernel $kern"
  # why_not runs in a subshell, so detect here too: wifi_down/ini_apply need INI, STOCK_KO, WIFI_MOD, WIFI_HALS.
  REC_HALS=1 detect_wifi
  w=$(why_not)
  [ -z "$w" ] || fail "$w"
  echo "wifi7" > "$V/choices"

  wifi_down
  # From here on, fail() rolls back to stock (wifi_down handles its own failures).
  ROLLBACK=1
  bdf_apply
  ini_apply
  sup_apply
  load_wifi_driver || fail "could not reload $STOCK_KO: $(dmesg | tail -n 3 | tr '\n' ' ')"
  wifi_up
  sup_check
  enable_wifi7_setting
  if apply_extra_ff; then
    restart_framework
  fi
  ROLLBACK=0
  touch /dev/s24wifi7_applied
  wait_for 8 connected >/dev/null 2>&1
  log "feature: $(cat /sys/wifi/feature 2>/dev/null)"
  log "status: $(cmd wifi status 2>/dev/null | grep -oE 'Wi-Fi standard: [^,]*' | head -1)"
  log "DONE"
  ;;
revert)
  [ "$(id -u)" = 0 ] || { echo "needs root" >&2; exit 1; }
  to_root_cgroup
  if [ "${S24W7_LOCKED:-0}" = 1 ] && [ -d "$LOCK" ]; then
    echo $$ > "$LOCK/pid"
  else
    take_lock || { echo "another operation is running (see $L)" >&2; exit 3; }
  fi
  trap 'rm -rf "$LOCK"' EXIT
  : > "$L"
  phone_facts
  REC_HALS=1 detect_wifi
  log "reverting S24+ Wi-Fi 7 binds to stock"
  need_fw=0
  bound "$FF" && need_fw=1
  wifi_down
  unmount_wifi_binds
  load_wifi_driver || log "warning: insmod $STOCK_KO failed"
  wifi_up
  restore_wifi7_setting
  rm -f /dev/s24wifi7_applied
  [ "$need_fw" = 1 ] && restart_framework
  log "feature: $(cat /sys/wifi/feature 2>/dev/null)"
  log "DONE"
  ;;
start)
  [ "$(id -u)" = 0 ] || { echo "needs root" >&2; exit 1; }
  cmd=${2:-apply}
  case "$cmd" in apply|revert) ;; *) echo "usage: wifi7.sh start [apply|revert]" >&2; exit 2 ;; esac
  to_root_cgroup
  take_lock || { echo "another operation is running (see $L)" >&2; exit 3; }
  : > "$L"
  S24W7_LOCKED=1 nsenter -t 1 -m -- setsid /system/bin/sh "$D/wifi7.sh" "$cmd" </dev/null >/dev/null 2>&1 &
  n=30
  while [ "$n" -gt 0 ] && [ "$(cat "$LOCK/pid" 2>/dev/null)" = $$ ]; do
    n=$((n - 1))
    sleep 0.1
  done
  echo "started ($cmd); progress in $L"
  ;;
probe)
  phone_facts
  w=$(why_not)
  act=false
  is_on && act=true
  bdf_counts
  bdf_b=false; [ "$bdf_bnd" -gt 0 ] && bdf_b=true
  ini_b=false; [ -n "$INI" ] && bound "$INI" && ini_b=true
  sup_b=false; bound "$WPAS" && sup_b=true
  std=$(cmd wifi status 2>/dev/null | grep -oE 'Wi-Fi standard: [^,]*' | head -1 | sed 's/Wi-Fi standard: //')
  w7s=$(settings get secure sec_wifi_7_mode_enabled 2>/dev/null)
  wfeat=$(cat /sys/wifi/feature 2>/dev/null | tr -d '\r\n')
  printf '{"phone":{"model":"%s","platform":"%s","firmware":"%s","csc":"%s","android":"%s","kernel":"%s"},' \
    "$model" "$platform" "$build" "$csc" "$android" "$kern"
  printf '"available":%s,"why":"%s","active":%s,"bdf_bound":%s,"bdf_bound_count":%d,"bdf_total":%d,"ini_bound":%s,"sup_bound":%s,"wifi_mod":"%s","ini_path":"%s","wifi_feature":"%s","wifi_standard":"%s","sec_wifi_7_mode_enabled":"%s","autostart":%s,"applying":%s,"has_custom_sup":%s}\n' \
    "$([ -z "$w" ] && echo true || echo false)" "$w" "$act" "$bdf_b" "$bdf_bnd" "$bdf_tot" "$ini_b" "$sup_b" "$WIFI_MOD" "$INI" "$wfeat" "$std" "$w7s" \
    "$([ -f "$V/autostart" ] && echo true || echo false)" \
    "$(lock_alive && echo true || echo false)" \
    "$([ -f "$PL/wpa_supplicant" ] && echo true || echo false)"
  ;;
status)
  phone_facts
  detect_wifi
  bdf_counts
  echo "model:     $model ($platform), firmware $build ($csc)"
  echo "module:    ${WIFI_MOD:-none} ($STOCK_KO)"
  echo "bdf bind:  $bdf_bnd/$bdf_tot bound in $FW_DIR"
  echo "ini bind:  $INI ($([ -n "$INI" ] && bound "$INI" && echo bound || echo stock))"
  echo "sup bind:  $WPAS ($(bound "$WPAS" && echo custom || echo stock))"
  echo "feature:   $(cat /sys/wifi/feature 2>/dev/null || echo unreadable)"
  echo "setting:   sec_wifi_7_mode_enabled=$(settings get secure sec_wifi_7_mode_enabled 2>/dev/null)"
  echo "wifi:      $(cmd wifi status 2>/dev/null | grep -oE 'Wi-Fi standard: [^,]*' | head -1)"
  echo "autostart: $([ -f "$V/autostart" ] && echo on || echo off)"
  ;;
autostart)
  case "$2" in
    on)
      rm -f "$V/boot.skip" "$V/boot.pending"
      touch "$V/autostart"
      echo "autostart on"
      ;;
    off)
      rm -f "$V/autostart" "$V/boot.pending" "$V/boot.skip"
      echo "autostart off"
      ;;
    *)
      [ -f "$V/autostart" ] && echo "autostart on" || echo "autostart off"
      ;;
  esac
  ;;
boot)
  B=$V/boot.log
  blog() { echo "$(date '+%F %T') $*" >> "$B"; }
  note() { cmd notification post -S bigtext -t "S24+ Wi-Fi 7" s24wifi7 "$1" >/dev/null 2>&1; }
  # sec_wifi_7_mode_enabled lives in the settings DB and survives reboot; the binds don't.
  # So restore it on any boot where Wi-Fi 7 isn't applied again.
  [ -f "$V/autostart" ] || [ -f "$V/undo/sec_wifi_7_mode_enabled" ] || exit 0
  mkdir /dev/s24wifi7_boot.lock 2>/dev/null || exit 0
  to_root_cgroup
  n=600
  until [ "$(getprop sys.boot_completed)" = 1 ]; do
    n=$((n - 1)); [ "$n" = 0 ] && break; sleep 1
  done
  if [ ! -f "$V/autostart" ]; then
    restore_wifi7_setting
    blog "autostart off: restored sec_wifi_7_mode_enabled"
    exit 0
  fi
  sleep 30
  why=""
  [ -f "$V/boot.pending" ] && why="the last automatic apply did not finish"
  [ -f "$V/boot.skip" ] && why=$(cat "$V/boot.skip")
  if [ -n "$why" ]; then
    rm -f "$V/boot.pending" "$V/boot.skip"
    restore_wifi7_setting
    blog "skipped: $why"
    note "Wi-Fi 7 not applied at this boot: $why. Open KernelSU to retry."
    exit 0
  fi
  [ -f /dev/s24wifi7_applied ] && { blog "skipped: already applied in this boot"; exit 0; }
  touch "$V/boot.pending"; sync; blog "applying"
  sh "$D/wifi7.sh" apply; rc=$?
  rm -f "$V/boot.pending"
  [ "$rc" = 3 ] && { blog "skipped: apply already running"; exit 0; }
  if grep -q 'DONE$' "$L"; then
    blog "done"
    note "Wi-Fi 7 runtime config applied."
  else
    f=$(grep 'FAILED:' "$L" | tail -n 1 | cut -d' ' -f2-)
    blog "failed: $f"
    note "Wi-Fi 7 apply failed: $f (details: $L)"
  fi
  ;;
wifi7page)
  am start -n com.android.settings/.SubSettings \
    --es :settings:show_fragment com.samsung.android.settings.wifi.develop.WifiLabs7ModeSettingsFragment
  ;;
cleanup)
  n=0
  until [ "$(getprop sys.boot_completed)" = 1 ] && [ "$(getprop sys.user.0.ce_available)" = true ] && pm path android >/dev/null 2>&1; do
    n=$((n + 1)); [ "$n" -gt 4320 ] && exit 1; sleep 5
  done
  restore_wifi7_setting
  cd /
  rm -rf "$V"
  case "$0" in /dev/*) rm -f "$0" ;; esac
  exit 0
  ;;
*)
  echo "usage: wifi7.sh inspect [--save] | start [apply|revert] | apply | revert | probe | status | autostart [on|off] | wifi7page" >&2
  exit 2
  ;;
esac
