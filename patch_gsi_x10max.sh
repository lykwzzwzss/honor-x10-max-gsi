#!/bin/bash
# Universal Honor X10 Max (KKG-AN00 / MT6873 / HarmonyOS 2.0 VNDK 29) GSI Patcher
# Usage (in WSL2 as root):
#   bash patch_gsi_x10max.sh /mnt/d/path/to/gsi-vndklite.img
set -e

if [ -z "$1" ] || [ ! -f "$1" ]; then
    echo "Usage: sudo bash $0 <path_to_ext4_vndklite_gsi.img>"
    exit 1
fi

IMG="$1"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIBS_DIR="$SCRIPT_DIR/vndk29_huawei_libs"
MNT="/mnt/x10max_gsi_patch"

if [ ! -d "$LIBS_DIR/lib64/vndk-29" ]; then
    echo "ERROR: Missing $LIBS_DIR/lib64/vndk-29"
    exit 1
fi

mkdir -p "$MNT"
umount "$MNT" 2>/dev/null || true

# 1. Check free space via tune2fs (avoids ro->rw loop race on WSL2); grow ext4 by +16MB if needed
FREE_BLOCKS=$(/sbin/tune2fs -l "$IMG" | awk -F: '/Free blocks:/ {gsub(/ /, "", $2); print $2}')
BLOCK_SIZE=$(/sbin/tune2fs -l "$IMG" | awk -F: '/Block size:/ {gsub(/ /, "", $2); print $2}')
FREE_KB=$(( (FREE_BLOCKS * BLOCK_SIZE) / 1024 ))

if [ "$FREE_KB" -lt 8192 ]; then
    CUR_SZ=$(stat -c%s "$IMG")
    NEW_SZ=$((CUR_SZ + 16*1024*1024))
    echo "[*] Free space (${FREE_KB} KB) < 8 MB; growing image to $NEW_SZ bytes..."
    truncate -s "$NEW_SZ" "$IMG"
    e2fsck -fy "$IMG" || true
    resize2fs "$IMG"
fi

mount -t ext4 -o rw,loop "$IMG" "$MNT"
trap 'umount "$MNT" 2>/dev/null || true' EXIT

python3 - "$MNT" "$LIBS_DIR" <<'PYEOF'
import os, sys, shutil

mnt, libs_dir = sys.argv[1], sys.argv[2]

def get_selinux(path, default=b'u:object_r:system_file:s0\x00'):
    try:
        return os.getxattr(path, 'security.selinux')
    except OSError:
        return default

def set_selinux(path, ctx):
    if ctx:
        os.setxattr(path, 'security.selinux', ctx)

# --- FIX 1: SELinux 29.0.compat.cil ---
cil = os.path.join(mnt, 'system/etc/selinux/mapping/29.0.compat.cil')
assert os.path.exists(cil), f'Missing {cil}'
cil_ctx = get_selinux(cil)
cil_txt = open(cil, 'r', encoding='utf-8').read()
cil_rules = [
    ('; Honor X10 Max vendor_sepolicy.cil:278 fix', '(roletype object_r sysfs_graphics_fb0_lcd_model)'),
    ('; Honor X10 Max sensor HAL nanohub ready state read fix (MT6873)', '(allow hal_sensors_default sysfs_mtk_nanohub_state (file (ioctl read getattr lock map open)))'),
]
changed = False
for comment, rule in cil_rules:
    if rule not in cil_txt:
        if not cil_txt.endswith('\n'):
            cil_txt += '\n'
        cil_txt += f'{comment}\n{rule}\n'
        changed = True
if changed:
    open(cil, 'w', encoding='utf-8').write(cil_txt)
    os.chmod(cil, 0o644)
    os.chown(cil, 0, 0)
    set_selinux(cil, cil_ctx)
    print('[+] Patched 29.0.compat.cil')
else:
    print('[=] 29.0.compat.cil already patched')

# --- FIX 2: Huawei VNDK-29 & VNDK-SP-29 libs ---
apex = os.path.join(mnt, 'system/system_ext/apex/com.android.vndk.v29')
assert os.path.isdir(apex), f'Missing flattened VNDK-29 APEX dir: {apex}'
ref_lib = os.path.join(apex, 'lib64/libbinder.so')
if not os.path.exists(ref_lib):
    # Pick any existing .so as SELinux reference
    for fn in os.listdir(os.path.join(apex, 'lib64')):
        if fn.endswith('.so'):
            ref_lib = os.path.join(apex, 'lib64', fn)
            break
lib_ctx = os.getxattr(ref_lib, 'security.selinux')

vndk29_libs = sorted(os.listdir(os.path.join(libs_dir, 'lib64/vndk-29')))
vndksp29_libs = sorted(os.listdir(os.path.join(libs_dir, 'lib64/vndk-sp-29')))

copied = 0
for bits in ('lib64', 'lib'):
    for sub, libs in (('vndk-29', vndk29_libs), ('vndk-sp-29', vndksp29_libs)):
        for fn in libs:
            src = os.path.join(libs_dir, bits, sub, fn)
            dst = os.path.join(apex, bits, fn)
            shutil.copyfile(src, dst)
            os.chmod(dst, 0o644)
            os.chown(dst, 0, 0)
            set_selinux(dst, lib_ctx)
            copied += 1
print(f'[+] Injected {copied} Huawei VNDK-29/VNDK-SP-29 libraries into {apex}')

def append_list(path, items):
    ctx = get_selinux(path)
    lines = [l.strip() for l in open(path, 'r', encoding='utf-8').read().splitlines() if l.strip()]
    added = 0
    for it in items:
        if it not in lines:
            lines.append(it)
            added += 1
    open(path, 'w', encoding='utf-8').write('\n'.join(lines) + '\n')
    os.chmod(path, 0o644)
    os.chown(path, 0, 0)
    set_selinux(path, ctx)
    print(f'[+] Updated {os.path.basename(path)} (+{added} entries)')

append_list(os.path.join(apex, 'etc/vndkcore.libraries.29.txt'), vndk29_libs)
append_list(os.path.join(apex, 'etc/vndksp.libraries.29.txt'), vndksp29_libs)

# --- FIX 3: Huawei RIL factory-mode fix in /system/build.prop ---
bprop = os.path.join(mnt, 'system/build.prop')
assert os.path.exists(bprop), f'Missing {bprop}'
bp_ctx = get_selinux(bprop)
bp_txt = open(bprop, 'r', encoding='utf-8').read()
if 'ro.hw.vendor=' not in bp_txt:
    if not bp_txt.endswith('\n'):
        bp_txt += '\n'
    bp_txt += '\n# Honor X10 Max RIL fix (prevent factory mode ERAT=0,0)\nro.hw.vendor=all\nro.hw.country=cn\n'
    open(bprop, 'w', encoding='utf-8').write(bp_txt)
    os.chmod(bprop, 0o600)
    os.chown(bprop, 0, 0)
    set_selinux(bprop, bp_ctx)
    print('[+] Patched /system/build.prop with ro.hw.vendor=all & ro.hw.country=cn')
else:
    print('[=] /system/build.prop already has ro.hw.vendor')
PYEOF

sync
umount "$MNT"
trap - EXIT
e2fsck -fy "$IMG" || true
echo "[DONE] GSI patched cleanly for Honor X10 Max (KKG-AN00): $IMG"
