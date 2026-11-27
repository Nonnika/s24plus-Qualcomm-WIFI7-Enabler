# S24+ Wi-Fi 7 Enabler (KernelSU 模块 · 零分区写入)

[English](README.md) | **简体中文**

参考 `s23-ultra-tweaks` 的零分区修改架构，为**临时 Root（DFRoot + KernelSU）**下的**骁龙 8 Gen 3 版 Galaxy S24+（`SM-S926*` / Qualcomm WCN7851）**编写的运行时 Wi-Fi 7（802.11be / MLO）解锁模块。

> ✅ **SM-S9260 实机验证通过（v1.2.0）**：已在国行 Galaxy S24+（`SM-S9260` / `S9260ZCS6DZJ3` / Android 16 / KernelSU 临时 Root）实测成功启用 **Wi-Fi 7 (`11be`)**、**320 MHz 频宽** 与 **2882 Mbps (4K-QAM)** 链路速率，全程使用 100% 原厂 `amss20.bin` 固件、`qca_cld3_kiwi_v2.ko` 驱动、原厂 `wpa_supplicant` 与原厂射频校准，**零系统/厂商分区写入**。
>
> 🔬 **根因定位记录**：原厂 `/vendor/firmware/kiwi/bdwlan.elf*` 在 BDF 载荷偏移 `+0x370`（ELF 文件偏移 `0x770`）处将标志位设为 `0x40`（Bit 6），令固件屏蔽了 `WMI_SERVICE_11BE (241)` 并输出 `wma_update_target_ext_eht_cap: Target does not support 11BE`。本模块在 `/data/adb/s24wifi7/layers/` 复制原厂 `bdwlan.elf*`、仅清除 `+0x370` 的 Bit 6（`0x40 → 0x00`，并同步 XOR 校验字节 `0x40a` 保持 16 位 XOR 校验和 `0xffff` 不变），搭配 `WCNSS_qcom_cfg.ini` 的 MLO 参数通过 `mount -o bind,ro` 挂载后重载原厂驱动即可解锁。

---

## 1. 适用机型与原理

- **支持**：骁龙 8 Gen 3 版 Galaxy S24+（`SM-S9260` 国行/港台、`SM-S926U` / `SM-S926U1` 美版、`SM-S926W` 加版等，`ro.board.platform=pineapple`，芯片为高通 FastConnect 7800 / **WCN7851**）。
- **不支持**：Exynos 2400 版 S24+（如欧版 `SM-S926B`、韩版 `SM-S926N`），模块会在安装期直接拦截退出。
- **为什么不需要像 S23 Ultra 那样替换内核 `.ko`？**
  - S23 Ultra（WCN7850）出厂固件与 `qcacld-3.0` 驱动在编译期/固件层缺少 Wondertap 与完整 MLO 栈，才需要跨机移植 S24 Ultra 的 `kiwi_v2.ko` + `mhifix.ko` + `bwfix.ko`。
  - 骁龙版 S24+ 出厂驱动、固件与 `wpa_supplicant` 已自带完整的 11be/MLO 支持，仅通过 `bdwlan.elf*` 的单比特开关位（`+0x370` Bit 6）与 `WCNSS_qcom_cfg.ini` 关闭了 Wi-Fi 7。本模块因此**不替换内核模块、不替换 `amss20.bin` 固件**，仅在内存中对 `bdwlan.elf*` 与 `ini` 做只读 `bind` 挂载即可解锁。

---

## 2. 零分区写入与安全守则

与 `s23-ultra-tweaks` 保持完全一致的约束：

1. **绝不写入任何系统/厂商分区**（`/system`、`/vendor`、`/vendor_dlkm`、`/optics`、`/prism`）。所有修改均为：
   - `/data/adb/s24wifi7/layers/<boot_id>/bdf/bdwlan.elf*`（清除 `+0x370` Bit 6，保留 100% 原厂射频校准）→ `mount -o bind,ro` 覆盖 `/vendor/firmware/kiwi/bdwlan.elf*`；
   - `/data/adb/s24wifi7/layers/<boot_id>/WCNSS_qcom_cfg.ini` → `mount -o bind,ro` 覆盖原厂路径；
   - 可选：若原厂 `wpa_supplicant` 阉割了 11be/MLO，把 S24 Ultra 的 `wpa_supplicant` 放到 `/data/adb/s24wifi7/payload/wifi7/`，通过 `pbind`（BusyBox `remount,suid` 清除 `nosuid`）+ `/vendor/lib64` 内存占位 overlay 挂载；
   - 写入运行时设置 `settings put secure sec_wifi_7_mode_enabled 1`。该值保存在 `/data` 的设置数据库中、重启不会自动消失，因此模块会在 `revert`、卸载，以及**任何未重新应用的开机**（关闭开机自启或开机自启被跳过）时自动还原为原值。
   - **重启即自动恢复原厂**：所有挂载都在 init 命名空间（`nsenter -t 1 -m`）的内存中，重启后消失（模块带 `skip_mount` 哨兵文件，KernelSU 不会自动挂载模块目录）；上面的设置项也会在开机后被还原。
2. **绝不触碰销售码**（`sales_code.dat`、`mps_code.dat`、`omc.info` 等）。
3. **绝不重启 `servicemanager`**；默认无需重启 `zygote`。
4. **防卡开机保护**：开启 `autostart` 时，每次开机等系统就绪后自动重应用，写入 `$V/boot.pending` 哨兵；若中途异常重启，下次开机自动跳过一次防止循环重启。

---

## 3. 使用步骤

### 第 1 步：构建并安装模块
在电脑上执行构建脚本生成 `out/s24plus-wifi7-v1.2.0.zip`（或直接下载 Releases 中的预构建包）：

```bash
bash build.sh
```

在手机端打开 **KernelSU → 模块 → 安装**，选择生成的 zip 后重启手机（DFRoot 会在开机后自动加载 KernelSU）。

### 第 2 步：先做只读体检（强烈建议）
安装重启后、未修改任何配置前，先执行只读检查（不写入任何文件；加 `--save` 时仅把报告保存到 `/sdcard/Download`）：

```bash
adb shell su -c "sh /data/adb/modules/s24plus_wifi7/wifi7.sh inspect --save"
```

重点观察输出中的 4 项：
1. **`detected module` / `stock .ko`**：是否识别到 `kiwi_v2` 或 `qca_cld3_*` 模块路径；
2. **`Driver Config` (`WCNSS_qcom_cfg.ini`)**：原厂是否已有 `gEnable11be=0`、`mlo_support_link_num=0` 等禁用项；
3. **`11be/MLO string hits in stock wpa_supplicant`**：
   - 如果已有大量 `802.11be` / `mlo` / `eht` 字符串，说明原厂 `wpa_supplicant` 已支持，**无需额外文件**；
   - 如果完全没有命中，才需要从同 Android 大版本的 S24 Ultra 提取 `wpa_supplicant`（和缺失时的 `android.hardware.wifi.supplicant-V2-ndk.so`）放入 `/data/adb/s24wifi7/payload/wifi7/`，模块会自动挂载并在连不上网时自动回滚到原厂 `wpa_supplicant`。
4. **`floating_feature.xml Wi-Fi/11be tags`**：若未来发现需要额外 `SEC_FLOATING_FEATURE_*` 开关，可写入 `/data/adb/s24wifi7/extra_ff.conf`（格式 `TAG=VALUE`），模块会自动在内存中覆盖并重启 `zygote`。

### 第 3 步：应用并验证
- 在 **KernelSU → 模块 → S24+ Wi-Fi 7 Enabler → 页面图标（WebUI）** 点击 **启用 Wi-Fi 7**（或点击 Action ▶ 按钮，或执行 `adb shell su -c "sh /data/adb/modules/s24plus_wifi7/wifi7.sh start apply"`）。
- Wi-Fi 会短暂断开约 15 秒以安全停止 SoftAP / `wpa_supplicant` / Wi-Fi HAL、卸载并重载内核驱动。
- 验证命令：
  ```bash
  # 查看当前连接的 Wi-Fi 标准（连上 Wi-Fi 7 路由器后应显示 802.11be / MLO Link Id）
  adb shell cmd wifi status
  # 打开三星隐藏的 Connectivity Labs -> Wi-Fi 7 mode 开关页
  adb shell su -c "sh /data/adb/modules/s24plus_wifi7/wifi7.sh wifi7page"
  ```

---

## 4. 回滚与卸载

- **临时恢复原厂（不重启）**：在 WebUI 点击 **恢复原厂状态**，或运行：
  ```bash
  adb shell su -c "sh /data/adb/modules/s24plus_wifi7/wifi7.sh start revert"
  ```
- **重启恢复**：直接重启手机即可回到原厂状态，`sec_wifi_7_mode_enabled` 会在开机完成后自动还原（若开启了开机自启，请先在 WebUI 关闭开关）。
- **彻底卸载**：在 KernelSU 中移除本模块并重启，`uninstall.sh` 会在下次解锁后自动还原 `sec_wifi_7_mode_enabled` 并清理 `/data/adb/s24wifi7`。

---

## 5. 目录结构

```text
.
├── build.sh                  # 模块打包与脚本语法检查脚本
├── device/
│   └── wifi7.sh              # 核心运行时脚本（inspect / apply / revert / probe / boot / cleanup）
└── module/
    ├── module.prop           # KernelSU 模块元信息
    ├── customize.sh          # 安装期机型与平台校验（拦截非高通机型）
    ├── service.sh            # 开机自启入口（nsenter 进入 init 命名空间）
    ├── action.sh             # KernelSU Action 按钮入口
    ├── uninstall.sh          # 卸载后清理入口
    ├── skip_mount            # 禁止 KernelSU 自动挂载模块目录
    └── webroot/
        └── index.html        # KernelSU WebUI 管理页面
```

---

## 6. 致谢与协议

- 零分区写入与运行时挂载架构参考 [s23-ultra-tweaks](https://github.com/dtechterminal/s23-ultra-tweaks)。
- 本项目基于 **GPL-2.0** 协议开源，详见 [LICENSE](LICENSE)。
