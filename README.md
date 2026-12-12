# 荣耀 X10 Max (`KKG-AN00` / MT6873) 免 TWRP 刷入 GSI 完整经验与工具包

## 1. 适用机型与前提
- **机型**：荣耀 X10 Max（`KKG-AN00` / `HWKKG-M`，天玑 800 MT6873，内核 `4.14.141+`）
- **底包**：HarmonyOS `2.0.0.274`（Android 10 / VNDK 29，A-only 动态分区 `super` = 4.41 GiB）
- **前提**：已解 Bootloader（BROM 补丁 `lk`）；PC 已安装 `adb` / `fastboot`（建议 v37+）与 **WSL2**（Linux 内核支持 ext4 挂载，用于打补丁）。
- **GSI 选型要求**：
  - 架构：**`arm64-bvS-vndklite`** 或 **`arm64-ab-vndklite`**（必须选 **VNDKLite**，否则 `vendor` 分区无法兼容）；
  - 版本：**强烈建议 Android 11（R）**（已实测 **Phh A11 `v313`** 与 **dotOS 5.2 A11** 均顺利进系统；内核 `4.14.141+` 升 Android 13 存在早期 `init` 跨代风险，Android 14/15 强依赖新 eBPF 不可用）。

---

## 2. 本工具包目录说明 (`x10max_gsi_kit/`)
- `patch_gsi_x10max.sh`：一键 WSL2 补丁脚本，自动为任意 ext4 VNDKLite GSI 注入全部 3 项荣耀 X10 Max 必选修复；
- `vndk29_huawei_libs/`：从原厂 `system_stock.img` 提取好的 **26 个华为私有 VNDK-29 / VNDK-SP-29 动态库**（64 位 + 32 位，无需再留 2.3 GB 原厂镜像）；
- `recovery_tools/`：USB 大容量存储日志导出专用 Recovery（`recovery_ramdisk_phh_trace_collect.img` + `misc_recovery.img`，仅在排查不开机时使用）。

---

## 3. 荣耀 X10 Max 刷 GSI 必须绕过的 5 个核心坑
1. **华为 `ta_parts` 校验**：
   - `boot`、`vbmeta_system`、`vbmeta_vendor`、`vbmeta_odm`、`vbmeta_hw_product` 等受 `lk` 严格校验，**绝对不要修改或刷入改过的 `boot.img` / `vbmeta_system.img`**（否则开机 2 秒回弹 Fastboot）。
   - 顶层 `vbmeta` 不在 `ta_parts` 中，刷一次禁用校验即可：`fastboot --disable-verity --disable-verification flash vbmeta backup\vbmeta.img`。
2. **SELinux 策略编译崩溃（`InitFatalReboot` 回弹 Fastboot）**：
   - 原厂 `/vendor/etc/selinux/vendor_sepolicy.cil:278` 引用 `sysfs_graphics_fb0_lcd_model`，必须在 GSI 的 `/system/etc/selinux/mapping/29.0.compat.cil` 追加：
     `(roletype object_r sysfs_graphics_fb0_lcd_model)`
3. **华为私有 VNDK-29 库缺失（卡黄色第一屏不动）**：
   - 原厂 `/vendor/lib64/hw/keystore.mt6873.so` → `libxcollie.so` 依赖 `libhiview.so` 等 13 个华为私有库（含图形库 `vendor.huawei.hardware.graphics.common@1.0.so`），缺失会导致 `vendor.keymaster-3-0` 每秒崩溃死锁 `vold`。
   - 脚本会自动把 `vndk29_huawei_libs/` 中全部 26 个 `.so` 注入 `/system/system_ext/apex/com.android.vndk.v29/` 并注册到 `vndkcore.libraries.29.txt` / `vndksp.libraries.29.txt`（保持 `u:object_r:system_lib_file:s0`）。
4. **华为 RIL 工厂模式锁 2G（无信号）**：
   - 缺少 `ro.hw.vendor` / `ro.hw.country` 时，`HwRmcRatSwHdlr` 会误判工厂模式并强制锁死 `ERAT=0,0`。
   - 脚本会自动在 `/system/build.prop` 写入 `ro.hw.vendor=all` 和 `ro.hw.country=cn`，开机即出 4G LTE 满格信号与数据网络。
5. **`hw_product` 逻辑分区不可彻底删除（必须保留 4 MB 占位，否则卡一屏/重启且无日志）**：
   - `fstab_dt` 中 `hw_product` 标志为 `wait,nofail,logical,avb`。`nofail` **只忽略文件系统挂载失败**；如果直接删掉 `hw_product` 分区本身，`first_stage_init` 在更早的逻辑分区映射 / `avb` 初始化阶段就会失败或卡死在 `post-fs` 之前（`rw-system.sh` 都来不及执行）。
   - **正确扩充 `system` 空间的方法**：在 `fastbootd` 下把 `hw_product` 缩成 **4 MB 空占位分区**（`4194304` 字节），既能给 `system` 腾出约 **3.73 GiB** 空间（原上限 2.28 GiB），又能让 `first_stage_init` 顺利跳过挂载继续开机。

---

## 4. 完整刷入步骤（免 TWRP）

### 第一步：给下载的 GSI 一键打补丁（在 Windows PowerShell 中调用 WSL2）
先解压 `.img.xz` 得到 `.img`，再运行（脚本已改用 `tune2fs -l` 探测空间，避免 WSL2 `ro -> rw` 挂载锁竞争）：
```powershell
wsl -u root -e bash -c "sed -i 's/\r$//' /mnt/d/vibecoding/x10max/x10max_gsi_kit/patch_gsi_x10max.sh && bash /mnt/d/vibecoding/x10max/x10max_gsi_kit/patch_gsi_x10max.sh /mnt/d/vibecoding/x10max/gsi/你的GSI镜像.img"
```

### 第二步：首次刷 GSI 禁用 `vbmeta` 校验（只需做一次）
进入 **底层 Fastboot**（关机/重启时按住 `音量下` 插线）：
```powershell
fastboot --disable-verity --disable-verification flash vbmeta d:\vibecoding\x10max\backup\vbmeta.img
```

### 第三步：进入 `fastbootd` 刷入 `system`
> 💡 **小提示**：
> - 开机状态下可直接执行 `adb reboot fastboot` 一次直入 `fastbootd`（不经过底层 Fastboot，通常不会误触华为 Recovery）；
> - 如果在底层 Fastboot 切 `fastbootd` 遇到误进“系统恢复界面”，先执行一次 `fastboot reboot bootloader` 重进底层 Fastboot，再执行 `fastboot reboot fastboot`。
```powershell
adb reboot fastboot
# 或在底层 Fastboot 下执行：
# fastboot reboot fastboot
```
等待约 45–50 秒进入 `fastbootd`（`fastboot getvar is-userspace` 返回 `yes`）后：
- **如果 GSI 大于 2.28 GiB**（例如 `dotOS 5.2` 约 3.42 GiB），**不要彻底删除 `hw_product`**，而是把它缩为 **4 MB 占位分区**（`4194304` 字节，使 `system` 上限扩至约 **3.73 GiB**，**也不要动 `vbmeta_hw_product`**）：
  ```powershell
  fastboot resize-logical-partition hw_product 4194304
  # 如果之前曾不小心删掉了 hw_product，用下面这句重建 4 MB 占位分区：
  # fastboot create-logical-partition hw_product 4194304
  ```
- 刷入打完补丁的 GSI：
  ```powershell
  fastboot flash system d:\vibecoding\x10max\gsi\你的GSI镜像.img
  ```

### 第四步：切回底层 Fastboot 双清并开机（跨大版本/换 ROM 必做）
> ⚠️ `fastboot -w` 和 `format:ext4 metadata` **必须在底层 Fastboot 执行**，不能在 `fastbootd` 执行；且 `metadata` 不能只 `erase`，必须格式化为 `ext4`！
```powershell
fastboot reboot bootloader
# 等待 3 秒回到底层 Fastboot 后：
fastboot -w
fastboot format:ext4 metadata
fastboot reboot
```

---

## 7. Release 成品与附加模块说明

在本仓库的 **Releases** 中可直接下载打包好的荣耀 X10 Max 专属全合包与两个增强模块（基于 `dotOS-R-v5.2-arm64-ab-vndklite-VANILLA-OFFICIAL` 构建）：

### 1. 全合包 GSI：`dotOS-R-v5.2-x10max-allinone.img.xz`
解压得到 `.img` 后，按第 4 节（`fastbootd` 缩 `hw_product` 为 4 MB + 刷入 `system`）即可直接使用，已内置全部适配：
- **基础开机与 RIL 修复**：`29.0.compat.cil`、26 个华为 VNDK-29 动态库、`ro.hw.vendor=all` & `ro.hw.country=cn`。
- **5G 槽位 (`nrslot`) 自动同步**：通过 `vndk.rc` 监听 `sys.boot_completed=1` 与 `persist.vendor.radio.simswitch=*`，自动同步 `persist.vendor.radio.nrslot` 并重启 `vendor.ril-daemon-mtk`。
- **全量程 4095 背光修复**：内置 `lights.mt6873_4095.so` 并在 `rw-system.sh` 中挂载，免额外 Magisk 模块，亮度调节全段线性。
- **ST21NFC 修复**：注入 6 项 NFC 权限 XML 与 `/odm/etc/libnfc-nci-st.conf`，跳过华为 `libnfc` 绑定。
- **屏幕与 UI 适配**：水滴刘海（`105px` 状态栏高度）、圆角安全边距、`qs_tile_background_size=48dp`（修复 480dpi 下快捷设置圆形磁贴边缘裁切）。
- **深度简体中文汉化 & 字体**：dotOS 设置/桌面扩展/SystemUI/Treble 汉化 Overlay，内置 **苹方 UI (PingFang)** 与 **筑紫s丸 (犬神志)** 字体。
- **音频与调度优化**：`ro.config.media_vol_steps=30`（30 阶媒体音量）+ 自定义外放音量曲线（前 40% 占 60% 响度幅度、后 60% 占最后 40%）；`vm.swappiness` 与 `memcg` 设为 `10`（减少 8GB 大内存下无谓的 ZRAM 压缩开销），`top-app` `schedtune.boost=4`，UFS `sda` 设为 `noop`。
- **彩色通知图标（免 LSPosed）**：修改 `SystemUI.apk`（`StatusBarIconView`、`NotificationIconAreaController`、`NotificationHeaderViewWrapper`，使用原厂 AOSP `platform` 密钥重签），状态栏与下拉通知卡片左上角统一显示应用彩色桌面图标（系统核心通知保留单色）。
- **相机 HAL / 手电筒开机自恢复**：开机时自动重启 `camerahalserver` / `cameraserver` 并重载 `SystemUI`，解决偶发 `0 devices` 导致手电筒磁贴显示摄像头占用的问题。
- **常用组件替换**：移除自带旧浏览器，内置 **Via**、**Cromite SystemWebView 153** 与 **讯飞输入法**。

### 2. 附加模块 1：`DolbyAtmos_ZTE_v1.1.7_x10max.zip`（Kitsune / Magisk 模块）
- 基于 ZTE A2019 Pro Dolby Atmos (`v1.1.7`) 适配荣耀 X10 Max（MT6873）；
- 修复桌面自适应图标（紫色渐变背景 + 居中白标）；
- 重启 `android.hardware.audio@5.0-service-mediatek` 并移除 `audio_policy_configuration.xml` 中的 `deep_buffer` 旁路（`audio.deep_buffer.media=false`），确保所有音乐/视频/直播走 `PRIMARY` 线程真正经过 `DAP FULL`。

### 3. 附加模块 2：`X10Max_MTK_PQ_Tuner.zip`（Kitsune / Magisk 模块）
- 交互式音量键调校模块（刷入时通过 **音量上/下键** 分别开关联发科 **AAL 环境光/背光增强**、**DC/视频画质增强 (`pq_video_en`)**、**HDR**、**AI PQ** 等 6 项 PQ 特性与屏幕色彩饱和度）；
- 适合不喜欢 MTK 视频自动过饱和/锐化增强、希望还原真实色彩的用户。

---

## 5. 开机后体验微调
- **边缘圆角安全区**（状态栏防切角）：
  ```powershell
  adb shell settings put secure sysui_rounded_content_padding 12
  ```
  *(按个人观感微调数值 10–18；原厂水滴刘海参数为 `ro.config.hw_notch_size=132,52,474,105`)*
- **背光亮度异常**：原机 `/sys/class/leds/lcd-backlight` 最大亮度为 `4095`，如亮度条不线性，可在 **设置 -> Phh Treble Settings -> Misc features** 中开启对应背光修复选项。
- **排障注意事项**：
  - **禁止触发 Phh 内置 `/cache/phh-adb`**：MT6873 `4.14.141+` 内核执行 `rm -Rf /config/usb_gadget` 会触发 `mtp_free_inst` 内核空指针 Panic。
  - **免拆机 U 盘抓日志**：如遇卡屏不开机，可将 `recovery_tools/recovery_ramdisk_phh_trace_collect.img` 刷入 `recovery_ramdisk`、`misc_recovery.img` 刷入 `misc` 并重启，约 25 秒后电脑会弹出 `X10MAX LOGS` U 盘导出 `/cache/phh/logs` 与 `pstore`（日常使用或进 `fastbootd` 前记得刷回 `backup/recovery_ramdisk.img` 和 `backup/misc.img`）。

---

## 6. 随时完整回退原厂 HarmonyOS
进入底层 Fastboot，把 `d:\vibecoding\x10max\backup\` 里的 `super.img`、`vbmeta.img`、`recovery_ramdisk.img` 刷回并双清即可 100% 恢复原厂：
```powershell
fastboot flash super d:\vibecoding\x10max\backup\super.img
fastboot flash vbmeta d:\vibecoding\x10max\backup\vbmeta.img
fastboot flash recovery_ramdisk d:\vibecoding\x10max\backup\recovery_ramdisk.img
fastboot -w
fastboot format:ext4 metadata
fastboot reboot
```

---

## 7. Release 成品与附加模块说明

在本仓库的 **Releases** 中可直接下载打包好的荣耀 X10 Max 专属全合包与两个增强模块（基于 `dotOS-R-v5.2-arm64-ab-vndklite-VANILLA-OFFICIAL` 构建）：

### 1. 全合包 GSI：`dotOS-R-v5.2-x10max-allinone.img.xz`
解压得到 `.img` 后，按第 4 节（`fastbootd` 缩 `hw_product` 为 4 MB + 刷入 `system`）即可直接使用，已内置全部适配：
- **基础开机与 RIL 修复**：`29.0.compat.cil`、26 个华为 VNDK-29 动态库、`ro.hw.vendor=all` & `ro.hw.country=cn`。
- **5G 槽位 (`nrslot`) 自动同步**：通过 `vndk.rc` 监听 `sys.boot_completed=1` 与 `persist.vendor.radio.simswitch=*`，自动同步 `persist.vendor.radio.nrslot` 并重启 `vendor.ril-daemon-mtk`。
- **全量程 4095 背光修复**：内置 `lights.mt6873_4095.so` 并在 `rw-system.sh` 中挂载，免额外 Magisk 模块，亮度调节全段线性。
- **ST21NFC 修复**：注入 6 项 NFC 权限 XML 与 `/odm/etc/libnfc-nci-st.conf`，跳过华为 `libnfc` 绑定。
- **屏幕与 UI 适配**：水滴刘海（`105px` 状态栏高度）、圆角安全边距、`qs_tile_background_size=48dp`（修复 480dpi 下快捷设置圆形磁贴边缘裁切）。
- **深度简体中文汉化 & 字体**：dotOS 设置/桌面扩展/SystemUI/Treble 汉化 Overlay，内置 **苹方 UI (PingFang)** 与 **筑紫s丸 (犬神志)** 字体。
- **音频与调度优化**：`ro.config.media_vol_steps=30`（30 阶媒体音量）+ 自定义外放音量曲线（前 40% 占 60% 响度幅度、后 60% 占最后 40%）；`vm.swappiness` 与 `memcg` 设为 `10`（减少 8GB 大内存下无谓的 ZRAM 压缩开销），`top-app` `schedtune.boost=4`，UFS `sda` 设为 `noop`。
- **彩色通知图标（免 LSPosed）**：修改 `SystemUI.apk`（`StatusBarIconView`、`NotificationIconAreaController`、`NotificationHeaderViewWrapper`，使用原厂 AOSP `platform` 密钥重签），状态栏与下拉通知卡片左上角统一显示应用彩色桌面图标（系统核心通知保留单色）。
- **相机 HAL / 手电筒开机自恢复**：开机时自动重启 `camerahalserver` / `cameraserver` 并重载 `SystemUI`，解决偶发 `0 devices` 导致手电筒磁贴显示摄像头占用的问题。
- **常用组件替换**：移除自带旧浏览器，内置 **Via**、**Cromite SystemWebView 153** 与 **讯飞输入法**。

### 2. 附加模块 1：`DolbyAtmos_ZTE_v1.1.7_x10max.zip`（Kitsune / Magisk 模块）
- 基于 ZTE A2019 Pro Dolby Atmos (`v1.1.7`) 适配荣耀 X10 Max（MT6873）；
- 修复桌面自适应图标（紫色渐变背景 + 居中白标）；
- 重启 `android.hardware.audio@5.0-service-mediatek` 并移除 `audio_policy_configuration.xml` 中的 `deep_buffer` 旁路（`audio.deep_buffer.media=false`），确保所有音乐/视频/直播走 `PRIMARY` 线程真正经过 `DAP FULL`。

### 3. 附加模块 2：`X10Max_MTK_PQ_Tuner.zip`（Kitsune / Magisk 模块）
- 交互式音量键调校模块（刷入时通过 **音量上/下键** 分别开关联发科 **AAL 环境光/背光增强**、**DC/视频画质增强 (`pq_video_en`)**、**HDR**、**AI PQ** 等 6 项 PQ 特性与屏幕色彩饱和度）；
- 适合不喜欢 MTK 视频自动过饱和/锐化增强、希望还原真实色彩的用户。
