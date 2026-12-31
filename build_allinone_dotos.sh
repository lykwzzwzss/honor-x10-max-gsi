#!/bin/bash
set -e

KIT_DIR="/mnt/d/vibecoding/x10max/x10max_gsi_kit"
SCRATCH="/mnt/c/Users/Kokomi/.gemini/antigravity/brain/e435ff67-55f7-4b66-8815-419baad3d401/scratch"
SRC_XZ="/mnt/d/vibecoding/x10max/gsi/dotOS-R-v5.2-arm64-ab-vndklite-VANILLA-OFFICIAL.img.xz"
OUT_IMG="/mnt/d/vibecoding/x10max/gsi/dotOS-R-v5.2-x10max-allinone.img"
MNT="/mnt/x10max_allinone"

echo "[1/4] Decompressing clean dotOS 5.2 image..."
xz -dkc "$SRC_XZ" > "$OUT_IMG"

echo "[2/4] Applying Honor X10 Max base patches (SELinux, VNDK29, RIL)..."
bash "$KIT_DIR/patch_gsi_x10max.sh" "$OUT_IMG"

echo "[3/4] Mounting $OUT_IMG and injecting Display, NFC, Brightness, L10n, and Fonts..."
mkdir -p "$MNT"
umount "$MNT" 2>/dev/null || true
mount -t ext4 -o rw,loop "$OUT_IMG" "$MNT"
trap 'umount "$MNT" 2>/dev/null || true' EXIT

python3 - "$MNT" "$KIT_DIR" "$SCRATCH" <<'PYEOF'
import os, sys, shutil

mnt, kit, scratch = sys.argv[1], sys.argv[2], sys.argv[3]

def get_ctx(path, default=b"u:object_r:system_file:s0\x00"):
    try:
        return os.getxattr(path, "security.selinux")
    except OSError:
        return default

def install_file(src, rel_dst, mode=0o644, ctx=None):
    dst = os.path.join(mnt, rel_dst.lstrip("/"))
    parent = os.path.dirname(dst)
    if not os.path.exists(parent):
        os.makedirs(parent, exist_ok=True)
        # Ensure created dirs have proper owner/mode/SELinux context
        cur = parent
        sys_ctx = b"u:object_r:system_file:s0\x00"
        while cur.startswith(mnt) and cur != mnt:
            os.chmod(cur, 0o755)
            os.chown(cur, 0, 0)
            try:
                os.getxattr(cur, "security.selinux")
            except OSError:
                os.setxattr(cur, "security.selinux", sys_ctx)
            cur = os.path.dirname(cur)
    shutil.copyfile(src, dst)
    os.chmod(dst, mode)
    os.chown(dst, 0, 0)
    if ctx is None:
        ctx = get_ctx(os.path.dirname(dst))
    os.setxattr(dst, "security.selinux", ctx)
    print(f"  + /{rel_dst.lstrip('/')}")

def write_file(content, rel_dst, mode=0o644, ctx=b"u:object_r:system_file:s0\x00"):
    dst = os.path.join(mnt, rel_dst.lstrip("/"))
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    with open(dst, "w", encoding="utf-8", newline="\n") as f:
        f.write(content)
    os.chmod(dst, mode)
    os.chown(dst, 0, 0)
    os.setxattr(dst, "security.selinux", ctx)
    print(f"  + /{rel_dst.lstrip('/')}")

# A. Overlays: Display + L10n + Fonts
ovl_dir_ctx = get_ctx(os.path.join(mnt, "system/product/overlay"))
for sub in ("overlays", "overlays_l10n", "overlays_fonts"):
    d = os.path.join(kit, sub)
    for fn in sorted(os.listdir(d)):
        if fn.endswith(".apk"):
            install_file(os.path.join(d, fn), f"system/product/overlay/{fn}", 0o644, ovl_dir_ctx)

# B. Custom Fonts + fonts_customization.xml
font_ctx = get_ctx(os.path.join(mnt, "system/product/fonts"))
fonts_stage = os.path.join(scratch, "fonts_stage")
for fn in sorted(os.listdir(fonts_stage)):
    if fn.endswith(".ttf"):
        install_file(os.path.join(fonts_stage, fn), f"system/product/fonts/{fn}", 0o644, font_ctx)
fc_dst = os.path.join(mnt, "system/product/etc/fonts_customization.xml")
install_file(os.path.join(fonts_stage, "fonts_customization.xml"), "system/product/etc/fonts_customization.xml", 0o644, get_ctx(fc_dst))

# C. NFC Permissions XMLs + ST21NFC conf
perm_ctx = get_ctx(os.path.join(mnt, "system/etc/permissions"))
nfc_features = {
    "android.hardware.nfc.xml": "android.hardware.nfc",
    "android.hardware.nfc.any.xml": "android.hardware.nfc.any",
    "android.hardware.nfc.hce.xml": "android.hardware.nfc.hce",
    "android.hardware.nfc.hcef.xml": "android.hardware.nfc.hcef",
    "android.hardware.nfc.uicc.xml": "android.hardware.nfc.uicc",
    "android.hardware.se.omapi.uicc.xml": "android.hardware.se.omapi.uicc",
}
for fn, feat in nfc_features.items():
    xml = f'<?xml version="1.0" encoding="utf-8"?>\n<permissions>\n    <feature name="{feat}" />\n</permissions>\n'
    write_file(xml, f"system/etc/permissions/{fn}", 0o644, perm_ctx)

st_conf = os.path.join(scratch, "libnfc-nci-st.conf")
assert os.path.exists(st_conf), f"Missing {st_conf}"
prod_conf_ctx = get_ctx(os.path.join(mnt, "system/product/etc/libnfc-nci.conf"))
install_file(st_conf, "system/product/etc/libnfc-nci.conf", 0o644, prod_conf_ctx)
install_file(st_conf, "system/etc/libnfc-nci.conf", 0o644, get_ctx(os.path.join(mnt, "system/etc")))

# D. Max Brightness HAL (.so with vendor_file SELinux label)
so_src = os.path.join(kit, "lights.mt6873_4095.so")
install_file(so_src, "system/phh/lights.mt6873_4095.so", 0o644, b"u:object_r:vendor_file:s0\x00")

# E. Patch /system/bin/rw-system.sh cleanly (no diag logger; disable old huawei libnfc bind; add backlight bind)
rw_path = os.path.join(mnt, "system/bin/rw-system.sh")
rw_ctx = get_ctx(rw_path)
rw_mode = os.stat(rw_path).st_mode & 0o7777
rw_txt = open(rw_path, "r", encoding="utf-8").read()
assert "X10MAX_DIAG_LOGGER" not in rw_txt, "Unexpected diag logger in clean source!"

old_nfc_line = "    mount -o bind /system/phh/libnfc-nci-huawei.conf /system/etc/libnfc-nci.conf"
assert old_nfc_line in rw_txt, "Missing expected huawei libnfc bind line in rw-system.sh"
rw_txt = rw_txt.replace(
    old_nfc_line,
    "    # Honor X10 Max uses ST21NFC /odm/etc/libnfc-nci-st.conf\n    [ -f /odm/etc/libnfc-nci-st.conf ] || mount -o bind /system/phh/libnfc-nci-huawei.conf /system/etc/libnfc-nci.conf",
    1,
)

backlight_hook = """
# Honor X10 Max full brightness fix (scale 0..255 -> 0..4080)
if [ -f /system/phh/lights.mt6873_4095.so ] && [ -f /vendor/lib64/hw/lights.mt6873.so ]; then
    if [ "$(cat /sys/class/leds/lcd-backlight/max_brightness 2>/dev/null)" = "4095" ]; then
        mount -o bind /system/phh/lights.mt6873_4095.so /vendor/lib64/hw/lights.mt6873.so || true
    fi
fi

# Honor X10 Max louder/linear speaker volume curve
if [ -f /system/phh/default_volume_tables.xml ] && [ -f /vendor/etc/default_volume_tables.xml ]; then
    mount -o bind /system/phh/default_volume_tables.xml /vendor/etc/default_volume_tables.xml || true
fi
"""
anchor = "# Disable secondary watchdogs"
assert anchor in rw_txt, "Missing watchdog anchor in rw-system.sh"
rw_txt = rw_txt.replace(anchor, backlight_hook + "\n" + anchor, 1)
write_file(rw_txt, "system/bin/rw-system.sh", rw_mode, rw_ctx)

# E2. Custom speaker volume curve + 30 media volume steps
vol_tables_xml = """<?xml version="1.0" encoding="UTF-8"?>
<volumes>
    <reference name="FULL_SCALE_VOLUME_CURVE">
        <point>0,0</point>
        <point>100,0</point>
    </reference>
    <reference name="SILENT_VOLUME_CURVE">
        <point>0,-9600</point>
        <point>100,-9600</point>
    </reference>
    <reference name="DEFAULT_SYSTEM_VOLUME_CURVE">
        <point>1,-2400</point>
        <point>33,-1800</point>
        <point>66,-1200</point>
        <point>100,-600</point>
    </reference>
    <reference name="DEFAULT_MEDIA_VOLUME_CURVE">
        <point>1,-5800</point>
        <point>20,-4000</point>
        <point>60,-1700</point>
        <point>100,0</point>
    </reference>
    <reference name="DEFAULT_DEVICE_CATEGORY_HEADSET_VOLUME_CURVE">
        <point>1,-4950</point>
        <point>33,-3350</point>
        <point>66,-1700</point>
        <point>100,0</point>
    </reference>
    <reference name="DEFAULT_DEVICE_CATEGORY_SPEAKER_VOLUME_CURVE">
        <point>1,-5800</point>
        <point>40,-2320</point>
        <point>100,0</point>
    </reference>
    <reference name="DEFAULT_DEVICE_CATEGORY_EARPIECE_VOLUME_CURVE">
        <point>1,-4950</point>
        <point>33,-3350</point>
        <point>66,-1700</point>
        <point>100,0</point>
    </reference>
    <reference name="DEFAULT_DEVICE_CATEGORY_EXT_MEDIA_VOLUME_CURVE">
        <point>1,-5800</point>
        <point>20,-4000</point>
        <point>60,-2100</point>
        <point>100,-1000</point>
    </reference>
</volumes>
"""
write_file(vol_tables_xml, "system/phh/default_volume_tables.xml", 0o644, b"u:object_r:vendor_configs_file:s0\x00")

bp_path = os.path.join(mnt, "system/build.prop")
bp_ctx = get_ctx(bp_path)
bp_mode = os.stat(bp_path).st_mode & 0o7777
bp_txt = open(bp_path, "r", encoding="utf-8").read()
if "ro.config.media_vol_steps=" not in bp_txt:
    bp_txt = bp_txt.rstrip() + "\nro.config.media_vol_steps=30\n"
    write_file(bp_txt, "system/build.prop", bp_mode, bp_ctx)

# F. Patch /system/bin/phh-on-boot.sh to ensure light-ext-hal-2-0 picks up bound HAL if started early
pob_path = os.path.join(mnt, "system/bin/phh-on-boot.sh")
pob_ctx = get_ctx(pob_path)
pob_mode = os.stat(pob_path).st_mode & 0o7777
pob_txt = open(pob_path, "r", encoding="utf-8").read()
sec_line = "setprop ctl.restart sec-light-hal-2-0"
assert sec_line in pob_txt
pob_txt = pob_txt.replace(
    sec_line,
    sec_line + """
if [ -f /system/phh/lights.mt6873_4095.so ] && [ -f /vendor/lib64/hw/lights.mt6873.so ]; then
    if ! cmp -s /system/phh/lights.mt6873_4095.so /vendor/lib64/hw/lights.mt6873.so 2>/dev/null; then
        mount -o bind /system/phh/lights.mt6873_4095.so /vendor/lib64/hw/lights.mt6873.so || true
    fi
    setprop ctl.restart light-ext-hal-2-0
fi
# Honor X10 Max camera HAL recovery (runs inside phh_on_boot before sleep 30; avoids SELinux pipe denial on dumpsys)
sleep 3
setprop ctl.restart camerahalserver
sleep 2
setprop ctl.restart cameraserver""",
    1,
)

# Honor X10 Max tuning + nrslot auto-sync script (triggered via vndk.rc)
tune_sh = """#!/system/bin/sh
# Honor X10 Max (MT6873) scheduling & 5G nrslot sync

# 1. Scheduling, memory, network & MTK power tuning
echo 10 > /proc/sys/vm/swappiness 2>/dev/null || true
echo 10 > /dev/memcg/memory.swappiness 2>/dev/null || true
echo 10 > /dev/memcg/apps/memory.swappiness 2>/dev/null || true
echo 10 > /dev/memcg/system/memory.swappiness 2>/dev/null || true
echo 4 > /dev/stune/top-app/schedtune.boost 2>/dev/null || true
echo noop > /sys/block/sda/queue/scheduler 2>/dev/null || true
echo 0 > /sys/block/sda/queue/iostats 2>/dev/null || true
echo cubic > /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || true
echo 3 > /proc/sys/net/ipv4/tcp_fastopen 2>/dev/null || true
echo 4000 > /sys/devices/system/cpu/cpufreq/schedutil/up_rate_limit_us 2>/dev/null || true
echo 1000 > /sys/devices/system/cpu/cpufreq/schedutil/down_rate_limit_us 2>/dev/null || true
echo 8 1 > /proc/ppm/policy_status 2>/dev/null || true

# 2. Sync persist.vendor.radio.nrslot with persist.vendor.radio.simswitch
simswitch="$(getprop persist.vendor.radio.simswitch)"
nrslot="$(getprop persist.vendor.radio.nrslot)"
case "$simswitch" in
    1|2)
        if [ "$nrslot" != "$simswitch" ]; then
            setprop persist.vendor.radio.nrslot "$simswitch"
            setprop ctl.restart vendor.ril-daemon-mtk
        fi
        ;;
esac

# 3. Stop spurious boot dumpstate services holding dumpstate_wakelock (blocks deep sleep)
setprop ctl.stop dumpstate 2>/dev/null || true
setprop ctl.stop dumpstatez 2>/dev/null || true
setprop ctl.stop bugreportd 2>/dev/null || true

# 4. Balanced Deep Doze tuning (enter Deep Doze ~2m after screen off; preserve maintenance windows)
if [ "$(getprop sys.boot_completed)" = "1" ] && [ -z "$(getprop sys.x10max.doze_tuned)" ]; then
    settings put global device_idle_constants "light_after_inactive_to=30000,light_pre_idle_to=60000,light_idle_to=300000,light_idle_factor=2.0,light_max_idle_to=900000,inactive_to=120000,sensing_to=0,locating_to=0,location_accuracy=20.0,motion_inactive_to=60000,idle_after_inactive_to=0,idle_pending_to=60000,max_idle_pending_to=120000,idle_pending_factor=2.0,idle_to=3600000,max_idle_to=21600000,idle_factor=2.0,min_time_to_alarm=600000" 2>/dev/null || true
    setprop sys.x10max.doze_tuned 1
fi

# 5. Default-enable Minimal brightness so linear lights HAL reaches hw=2 at slider minimum
if [ -z "$(getprop persist.sys.overlay.minimal_brightness)" ]; then
    setprop persist.sys.overlay.minimal_brightness true
fi

# 6. Sync Phh TrebleApp custom font selection into Android ThemeOverlayController
if [ "$(getprop sys.boot_completed)" = "1" ] && [ -z "$(getprop sys.x10max.font_synced)" ]; then
    phh_prefs="/data/user/0/me.phh.treble.app/shared_prefs/me.phh.treble.app_preferences.xml"
    if [ -f "$phh_prefs" ]; then
        phh_font="$(sed -n 's/.*name="key_custom_font_family">\\([^<]*\\)<.*/\\1/p' "$phh_prefs" 2>/dev/null | head -n 1)"
        if [ -n "$phh_font" ]; then
            cur_theme="$(settings get secure theme_customization_overlay_packages 2>/dev/null)"
            case "$cur_theme" in
                *android.theme.customization.font*)
                    new_theme="$(printf '%s' "$cur_theme" | sed "s/\\"android\\.theme\\.customization\\.font\\":\\"[^\\"]*\\"/\\"android.theme.customization.font\\":\\"$phh_font\\"/")"
                    if [ -n "$new_theme" ] && [ "$new_theme" != "$cur_theme" ]; then
                        settings put secure theme_customization_overlay_packages "$new_theme" 2>/dev/null || true
                    fi
                    ;;
                ""|"null"|"{}")
                    settings put secure theme_customization_overlay_packages "{\\"android.theme.customization.font\\":\\"$phh_font\\"}" 2>/dev/null || true
                    ;;
                *})
                    new_theme="${cur_theme%\\}},\\"android.theme.customization.font\\":\\"$phh_font\\"}"
                    settings put secure theme_customization_overlay_packages "$new_theme" 2>/dev/null || true
                    ;;
            esac
            if ! cmd overlay list 2>/dev/null | grep -q "^\\[x\\] $phh_font\\$"; then
                cmd overlay enable-exclusive --category "$phh_font" 2>/dev/null || true
            fi
        fi
    fi
    setprop sys.x10max.font_synced 1
fi
"""
write_file(tune_sh, "system/phh/x10max_tune.sh", 0o755, b"u:object_r:phhsu_exec:s0\x00")
write_file(pob_txt, "system/bin/phh-on-boot.sh", pob_mode, pob_ctx)

# F2. Patched SystemUI.apk (unified colored app icons in status bar & notification shade)
sysui_patch = os.path.join(kit, "patches", "SystemUI.apk")
assert os.path.exists(sysui_patch), f"Missing {sysui_patch}"
install_file(sysui_patch, "system/system_ext/priv-app/SystemUI/SystemUI.apk", 0o644, b"u:object_r:system_file:s0\x00")
sysui_oat = os.path.join(mnt, "system/system_ext/priv-app/SystemUI/oat")
if os.path.exists(sysui_oat):
    shutil.rmtree(sysui_oat)
    print("  - /system/system_ext/priv-app/SystemUI/oat (removed stale odex/vdex)")

# F3. Patch /system/lib64/libhwui.so: bypass Mali/MEOW eglWaitSyncKHR deadlock in EglManager::fenceWait
# Force AOSP sync_wait fallback path with 500ms timeout (prevents RenderThread/SurfaceTexture freeze & ANR)
import struct
hwui64_path = os.path.join(mnt, "system/lib64/libhwui.so")
with open(hwui64_path, "r+b") as f:
    f.seek(0x222398)
    orig_br = struct.unpack("<I", f.read(4))[0]
    assert orig_br == 0x34000668, f"Unexpected libhwui64 insn at 0x222398: {hex(orig_br)}"
    f.seek(0x222474)
    orig_to = struct.unpack("<I", f.read(4))[0]
    assert orig_to == 0x52817701, f"Unexpected libhwui64 insn at 0x222474: {hex(orig_to)}"
    f.seek(0x222398)
    f.write(struct.pack("<I", 0x14000033))  # B 0x222464 (skip eglWaitSyncKHR -> sync_wait)
    f.seek(0x222474)
    f.write(struct.pack("<I", 0x52803e81))  # MOVZ W1, #500 (500ms timeout)
print("  ~ /system/lib64/libhwui.so (EglManager::fenceWait -> sync_wait 500ms)")

# F4. Patch libstagefright.so (64-bit & 32-bit): raise ACodec::queryCapabilities OMX profile/level limit
#     Default 0x21 (33) truncates OMX.MTK.VIDEO.DECODER.AVC before High profile and HEVC at Main10/3.
sf64_path = os.path.join(mnt, "system/lib64/libstagefright.so")
with open(sf64_path, "r+b") as f:
    f.seek(0xb37cc)
    orig_sf64 = struct.unpack("<I", f.read(4))[0]
    assert orig_sf64 == 0x7100879f, f"Unexpected libstagefright64 insn at 0xb37cc: {hex(orig_sf64)}"
    f.seek(0xb37cc)
    f.write(struct.pack("<I", 0x7104079f))  # cmp w28, #0x101
print("  ~ /system/lib64/libstagefright.so (OMX profile/level query limit 33 -> 257)")

sf32_path = os.path.join(mnt, "system/lib/libstagefright.so")
with open(sf32_path, "r+b") as f:
    f.seek(0x71d94)
    orig_sf32 = struct.unpack("<H", f.read(2))[0]
    assert orig_sf32 == 0x2e21, f"Unexpected libstagefright32 insn at 0x71d94: {hex(orig_sf32)}"
    f.seek(0x71d94)
    f.write(struct.pack("<H", 0x2eff))  # cmp r6, #0xff
print("  ~ /system/lib/libstagefright.so (OMX profile/level query limit 33 -> 255)")

x10max_sensor_fix_sh = """#!/system/bin/sh
# Honor X10 Max (MT6873): sensors-hal-1-2_hw starts ~0.5s before /dev/hf_manager
# finishes permissions/restorecon at boot, leaving only 8 virtual sensors.
# Wait for nanohub ready & /dev/hf_manager, then restart HAL once if it missed it.

[ "$(getprop sys.x10max.sensor_fix_done)" = "1" ] && exit 0
setprop sys.x10max.sensor_fix_done 1

i=0
while [ $i -lt 30 ]; do
    state="$(cat /sys/bus/platform/drivers/mtk_nanohub/state 2>/dev/null)"
    case "$state" in
        ready*)
            [ -c /dev/hf_manager ] && break
            ;;
    esac
    sleep 0.2
    i=$((i + 1))
done

sleep 2

pid="$(pidof vendor.huawei.hardware.sensors@1.2-service 2>/dev/null)"
if [ -n "$pid" ]; then
    if ! ls -l /proc/"$pid"/fd 2>/dev/null | grep -q '/dev/hf_manager'; then
        setprop ctl.restart sensors-hal-1-2_hw
    fi
fi
"""
write_file(x10max_sensor_fix_sh, "system/phh/x10max_sensor_fix.sh", 0o755, b"u:object_r:phhsu_exec:s0\x00")

vndk_rc_path = os.path.join(mnt, "system/etc/init/vndk.rc")
vndk_rc_ctx = get_ctx(vndk_rc_path)
vndk_rc_mode = os.stat(vndk_rc_path).st_mode & 0o7777
vndk_rc_txt = open(vndk_rc_path, "r", encoding="utf-8").read()
x10max_rc_block = """
# Honor X10 Max sensor HAL early boot race fix
service x10max_sensor_fix /system/phh/x10max_sensor_fix.sh
    user root
    group root system
    seclabel u:r:phhsu_daemon:s0
    oneshot
    disabled

on property:ro.boottime.sensors-hal-1-2_hw=*
    start x10max_sensor_fix

# Honor X10 Max scheduling & 5G nrslot auto-sync
on property:sys.boot_completed=1
    exec u:r:phhsu_daemon:s0 root -- /system/phh/x10max_tune.sh

on property:persist.vendor.radio.simswitch=*
    exec u:r:phhsu_daemon:s0 root -- /system/phh/x10max_tune.sh
"""
if "/system/phh/x10max_tune.sh" not in vndk_rc_txt:
    vndk_rc_txt = vndk_rc_txt.rstrip() + "\n" + x10max_rc_block
write_file(vndk_rc_txt, "system/etc/init/vndk.rc", vndk_rc_mode, vndk_rc_ctx)

# G. Apps & WebView: remove stock Browser, add Via + Cromite WebView 153 + iFlytek IME (with arm64 libs)
import zipfile
sys_ctx = b"u:object_r:system_file:s0\x00"

stock_browser = os.path.join(mnt, "system/product/app/Browser")
if os.path.exists(stock_browser):
    shutil.rmtree(stock_browser)
    print("  - /system/product/app/Browser (removed stock browser)")

via_apk = "/mnt/d/vibecoding/x10max/via-release-cn.apk"
assert os.path.exists(via_apk), f"Missing {via_apk}"
install_file(via_apk, "system/product/app/Via/Via.apk", 0o644, sys_ctx)

wv_apk = os.path.join(scratch, "cromite_SystemWebView.apk")
assert os.path.exists(wv_apk), f"Missing {wv_apk}"
install_file(wv_apk, "system/product/app/webview/webview.apk", 0o644, sys_ctx)

ifly_apk = "/mnt/d/vibecoding/x10max/讯飞输入法_9.1.9466-GP.apk"
assert os.path.exists(ifly_apk), f"Missing {ifly_apk}"
install_file(ifly_apk, "system/product/app/iFlytekIME/iFlytekIME.apk", 0o644, sys_ctx)
lib_dir = os.path.join(mnt, "system/product/app/iFlytekIME/lib/arm64")
os.makedirs(lib_dir, exist_ok=True)
for d in (os.path.dirname(lib_dir), lib_dir):
    os.chmod(d, 0o755)
    os.chown(d, 0, 0)
    os.setxattr(d, "security.selinux", sys_ctx)
with zipfile.ZipFile(ifly_apk) as zf:
    for info in zf.infolist():
        if info.filename.startswith("lib/arm64-v8a/") and info.filename.endswith(".so"):
            fn = os.path.basename(info.filename)
            dst_so = os.path.join(lib_dir, fn)
            with open(dst_so, "wb") as f:
                f.write(zf.read(info))
            os.chmod(dst_so, 0o644)
            os.chown(dst_so, 0, 0)
            os.setxattr(dst_so, "security.selinux", sys_ctx)
            print(f"  + /system/product/app/iFlytekIME/lib/arm64/{fn}")

# H. Normalize build properties & fingerprint to stock Honor X10 Max (KKG-AN00)
#    and hide /system/phh directory listing from regular apps (keep adb/dev mode intact)
STOCK_FP = "Huawei/MT6873/MT6873_KKG-AN00:11/QP1A.190711.020/20230203165120:user/release-keys"
STOCK_ID = "QP1A.190711.020"
STOCK_INC = "20230203165120"

def patch_prop_file(rel_path, updates):
    path = os.path.join(mnt, rel_path.lstrip("/"))
    if not os.path.exists(path):
        print(f"  ! skip missing /{rel_path.lstrip('/')}")
        return
    ctx = get_ctx(path)
    mode = os.stat(path).st_mode & 0o7777
    lines = open(path, "r", encoding="utf-8").read().splitlines()
    seen = set()
    out = []
    for line in lines:
        if "=" in line and not line.lstrip().startswith("#"):
            k = line.split("=", 1)[0].strip()
            if k in updates:
                out.append(f"{k}={updates[k]}")
                seen.add(k)
                continue
        out.append(line)
    for k, v in updates.items():
        if k not in seen:
            out.append(f"{k}={v}")
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(out) + "\n")
    os.chmod(path, mode)
    os.chown(path, 0, 0)
    os.setxattr(path, "security.selinux", ctx)
    print(f"  ~ /{rel_path.lstrip('/')} ({len(updates)} props normalized)")

patch_prop_file("system/build.prop", {
    "ro.system.build.fingerprint": STOCK_FP,
    "ro.system.build.id": STOCK_ID,
    "ro.system.build.tags": "release-keys",
    "ro.system.build.type": "user",
    "ro.system.build.version.incremental": STOCK_INC,
    "ro.product.system.brand": "HONOR",
    "ro.product.system.device": "MT6873_KKG-AN00",
    "ro.product.system.manufacturer": "HUAWEI",
    "ro.product.system.model": "KKG-AN00",
    "ro.product.system.name": "KKG-AN00",
    "ro.build.id": STOCK_ID,
    "ro.build.display.id": STOCK_ID,
    "ro.build.version.incremental": STOCK_INC,
    "ro.build.type": "user",
    "ro.build.user": "builder",
    "ro.build.host": "huawei-build",
    "ro.build.tags": "release-keys",
    "ro.build.flavor": "KKG-AN00-user",
    "ro.product.locale": "zh-CN",
    "ro.build.product": "KKG-AN00",
    "ro.build.description": f"MT6873_KKG-AN00-user 11 {STOCK_ID} {STOCK_INC} release-keys",
    "ro.build.fingerprint": STOCK_FP,
    "ro.dot.device": "KKG-AN00",
    "ro.dot.fingerprint": STOCK_FP,
})

patch_prop_file("system/product/build.prop", {
    "ro.product.build.fingerprint": STOCK_FP,
    "ro.product.build.id": STOCK_ID,
    "ro.product.build.tags": "release-keys",
    "ro.product.build.type": "user",
    "ro.product.build.version.incremental": STOCK_INC,
    "ro.product.product.brand": "HONOR",
    "ro.product.product.device": "MT6873_KKG-AN00",
    "ro.product.product.manufacturer": "HUAWEI",
    "ro.product.product.model": "KKG-AN00",
    "ro.product.product.name": "KKG-AN00",
})

patch_prop_file("system/system_ext/build.prop", {
    "ro.system_ext.build.fingerprint": STOCK_FP,
    "ro.system_ext.build.id": STOCK_ID,
    "ro.system_ext.build.tags": "release-keys",
    "ro.system_ext.build.type": "user",
    "ro.system_ext.build.version.incremental": STOCK_INC,
    "ro.product.system_ext.brand": "HONOR",
    "ro.product.system_ext.device": "MT6873_KKG-AN00",
    "ro.product.system_ext.manufacturer": "HUAWEI",
    "ro.product.system_ext.model": "KKG-AN00",
    "ro.product.system_ext.name": "KKG-AN00",
})

# Keep ro.adb.secure untouched per user preference; disable ro.debuggable
patch_prop_file("system/etc/prop.default", {
    "ro.secure": "1",
    "ro.debuggable": "0",
})

phh_dir = os.path.join(mnt, "system/phh")
if os.path.isdir(phh_dir):
    os.chown(phh_dir, 0, 1000)  # root:system
    os.chmod(phh_dir, 0o750)
    print("  ~ /system/phh (chmod 0750 root:system)")
PYEOF

sync
umount "$MNT"
trap - EXIT

echo "[4/4] Running e2fsck -fy on $OUT_IMG..."
e2fsck -fy "$OUT_IMG" || true
/sbin/tune2fs -l "$OUT_IMG" | grep -E "Block count:|Free blocks:|Block size:"
ls -lh "$OUT_IMG"
echo "[DONE] Clean all-in-one Honor X10 Max GSI built: $OUT_IMG"
