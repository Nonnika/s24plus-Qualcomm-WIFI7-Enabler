# S24+ Wi-Fi 7 Enabler (KernelSU Module · Zero Partition Writes)

**English** | [简体中文](README_CN.md)

Modeled on the zero-partition-write architecture of `s23-ultra-tweaks`, this is a runtime Wi-Fi 7 (802.11be / MLO) enabler for **temporary-rooted (DFRoot + KernelSU) Snapdragon 8 Gen 3 Galaxy S24+ (`SM-S926*` / Qualcomm WCN7851)** devices.

> ✅ **Verified on real hardware — SM-S9260 (v1.2.0)**: Tested on a China-region Galaxy S24+ (`SM-S9260` / `S9260ZCS6DZJ3` / Android 16 / KernelSU temporary root), successfully enabling **Wi-Fi 7 (`11be`)**, **320 MHz channel width**, and **2882 Mbps (4K-QAM)** link speed while keeping 100% stock `amss20.bin` firmware, stock `qca_cld3_kiwi_v2.ko` driver, stock `wpa_supplicant`, and stock RF calibration with **zero writes to system/vendor partitions**.
>
> 🔬 **Root Cause Finding**: Stock `/vendor/firmware/kiwi/bdwlan.elf*` sets flag byte `0x40` (Bit 6) at BDF payload offset `+0x370` (ELF file offset `0x770`), causing the firmware to mask out `WMI_SERVICE_11BE (241)` and log `wma_update_target_ext_eht_cap: Target does not support 11BE`. This module copies the stock `bdwlan.elf*` into `/data/adb/s24wifi7/layers/`, clears only Bit 6 at `+0x370` (`0x40 → 0x00`, while updating the XOR checksum byte at `0x40a` to preserve the 16-bit XOR checksum `0xffff`), pairs it with MLO parameters in `WCNSS_qcom_cfg.ini`, bind-mounts them read-only (`mount -o bind,ro`), and reloads the stock Wi-Fi driver.

---

## 1. Supported Devices & How It Works

- **Supported**: Snapdragon 8 Gen 3 Galaxy S24+ (`SM-S9260` China/HK/TW, `SM-S926U` / `SM-S926U1` US, `SM-S926W` Canada, etc.; `ro.board.platform=pineapple`, Qualcomm FastConnect 7800 / **WCN7851**).
- **Not supported**: Exynos 2400 Galaxy S24+ (such as EU `SM-S926B`, Korea `SM-S926N`). The installer detects and aborts immediately on non-Qualcomm models.
- **Why doesn't this need kernel `.ko` replacement like S23 Ultra?**
  - The S23 Ultra (WCN7850) lacks Wondertap and a complete MLO stack in its stock firmware and `qcacld-3.0` driver, requiring out-of-tree S24 Ultra modules (`kiwi_v2.ko` + `mhifix.ko` + `bwfix.ko`).
  - The Snapdragon S24+ already ships with full 11be/MLO support in its stock driver, firmware, and `wpa_supplicant`; Wi-Fi 7 is disabled solely by a single bit (`+0x370` Bit 6) in `bdwlan.elf*` and settings in `WCNSS_qcom_cfg.ini`. Therefore, this module **replaces neither kernel modules nor `amss20.bin` firmware**—it unlocks Wi-Fi 7 purely via in-memory read-only bind mounts of `bdwlan.elf*` and the `.ini` config.

---

## 2. Zero Partition Writes & Safety Rules

Follows the exact same safety constraints as `s23-ultra-tweaks`:

1. **Never writes to any system or vendor partition** (`/system`, `/vendor`, `/vendor_dlkm`, `/optics`, `/prism`). All changes are runtime-only:
   - `/data/adb/s24wifi7/layers/<boot_id>/bdf/bdwlan.elf*` (clears `+0x370` Bit 6 while preserving 100% stock RF calibration) → `mount -o bind,ro` over `/vendor/firmware/kiwi/bdwlan.elf*`.
   - `/data/adb/s24wifi7/layers/<boot_id>/WCNSS_qcom_cfg.ini` → `mount -o bind,ro` over the stock config path.
   - Optional: If stock `wpa_supplicant` lacks 11be/MLO support on a given firmware, place the S24 Ultra's `wpa_supplicant` in `/data/adb/s24wifi7/payload/wifi7/`; the module mounts it via `pbind` (BusyBox `remount,suid` to clear `nosuid`) plus an in-memory overlay on `/vendor/lib64`.
   - Sets `settings put secure sec_wifi_7_mode_enabled 1`. Because this setting lives in `/data` and persists across reboots, the module automatically restores its original value on `revert`, uninstall, and **any boot where the tweak is not re-applied** (autostart disabled or skipped).
   - **Reboot restores stock**: All mounts live in memory inside init's mount namespace (`nsenter -t 1 -m`) and vanish on reboot (the module includes a `skip_mount` sentinel so KernelSU does not auto-mount it); the secure setting above is also restored on boot.
2. **Never touches the sales code** (`sales_code.dat`, `mps_code.dat`, `omc.info`, etc.).
3. **Never restarts `servicemanager`**; does not restart `zygote` by default.
4. **Boot-loop protection**: When `autostart` is enabled, a `$V/boot.pending` sentinel is written during boot-time apply. If the phone reboots unexpectedly mid-apply, the next boot automatically skips auto-apply once.

---

## 3. Usage

### Step 1: Build & Install the Module
Run the build script on your computer to generate `out/s24plus-wifi7-v1.2.0.zip` (or download a prebuilt zip from Releases):

```bash
bash build.sh
```

On the phone, open **KernelSU → Modules → Install**, select the zip, and reboot (DFRoot automatically reloads KernelSU on boot if enabled).

### Step 2: Run Read-Only Inspection (Recommended)
After rebooting and before applying any changes, run the read-only inspection (writes nothing; passing `--save` only saves the report to `/sdcard/Download`):

```bash
adb shell su -c "sh /data/adb/modules/s24plus_wifi7/wifi7.sh inspect --save"
```

Check these 4 items in the output:
1. **`detected module` / `stock .ko`**: Confirms detection of `kiwi_v2` or `qca_cld3_*` and its `.ko` path.
2. **`Driver Config` (`WCNSS_qcom_cfg.ini`)**: Shows whether stock config disables `gEnable11be=0`, `mlo_support_link_num=0`, etc.
3. **`11be/MLO string hits in stock wpa_supplicant`**:
   - If many `802.11be` / `mlo` / `eht` strings are present, stock `wpa_supplicant` already supports Wi-Fi 7 and **no extra files are needed**.
   - Only if there are zero hits do you need to extract `wpa_supplicant` (and `android.hardware.wifi.supplicant-V2-ndk.so` if missing) from an S24 Ultra firmware on the same major Android version and place them in `/data/adb/s24wifi7/payload/wifi7/`. The module will mount them automatically and roll back to stock `wpa_supplicant` if Wi-Fi fails to come up.
4. **`floating_feature.xml Wi-Fi/11be tags`**: If future firmwares require extra `SEC_FLOATING_FEATURE_*` overrides, add `TAG=VALUE` lines to `/data/adb/s24wifi7/extra_ff.conf`; the module will overlay them in memory and restart `zygote`.

### Step 3: Apply & Verify
- Open **KernelSU → Modules → S24+ Wi-Fi 7 Enabler → WebUI** and tap **Enable Wi-Fi 7** (or tap the Action ▶ button, or run `adb shell su -c "sh /data/adb/modules/s24plus_wifi7/wifi7.sh start apply"`).
- Wi-Fi will briefly disconnect for ~15 seconds to safely stop SoftAP / `wpa_supplicant` / Wi-Fi HAL and reload the kernel driver.
- Verify:
  ```bash
  # Check active Wi-Fi standard (should show 802.11be / MLO Link Id on a Wi-Fi 7 router)
  adb shell cmd wifi status
  # Open Samsung's hidden Connectivity Labs -> Wi-Fi 7 mode page
  adb shell su -c "sh /data/adb/modules/s24plus_wifi7/wifi7.sh wifi7page"
  ```

---

## 4. Revert & Uninstall

- **Revert without rebooting**: Tap **Restore Stock** in the WebUI, or run:
  ```bash
  adb shell su -c "sh /data/adb/modules/s24plus_wifi7/wifi7.sh start revert"
  ```
- **Restore via reboot**: Simply reboot the phone to return to stock; `sec_wifi_7_mode_enabled` is restored automatically after boot (turn off **Apply at every boot** in the WebUI first if enabled).
- **Complete uninstall**: Remove the module in KernelSU and reboot. `uninstall.sh` automatically restores `sec_wifi_7_mode_enabled` and cleans up `/data/adb/s24wifi7` after unlock.

---

## 5. Project Structure

```text
.
├── build.sh                  # Module packaging & shell syntax verification script
├── device/
│   └── wifi7.sh              # Core runtime script (inspect / apply / revert / probe / boot / cleanup)
└── module/
    ├── module.prop           # KernelSU module metadata
    ├── customize.sh          # Install-time model & platform check (blocks non-Qualcomm devices)
    ├── service.sh            # Boot-time autostart entry (nsenter into init's mount namespace)
    ├── action.sh             # KernelSU Action button entry
    ├── uninstall.sh          # Post-uninstall cleanup entry
    ├── skip_mount            # Prevents KernelSU from auto-mounting the module directory
    └── webroot/
        └── index.html        # KernelSU WebUI management page
```

---

## 6. Credits & License

- Zero-partition-write and runtime mount architecture inspired by [s23-ultra-tweaks](https://github.com/dtechterminal/s23-ultra-tweaks).
- Licensed under **GPL-2.0**. See [LICENSE](LICENSE) for details.
