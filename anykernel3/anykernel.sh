### AnyKernel3 Ramdisk Mod Script
## Xiaomi 17 Ultra (nezha) / SM8850
## android16-6.12 GKI + MiCode nezha-w-oss
## Layer 3 Anti-Brick: Strictly boot-only, nezha device-locked, mandatory pre-flash boot backup
## NEVER touches init_boot, vendor_boot, dtbo, vbmeta, super, or installs modules during flash.

### AnyKernel setup
# global properties
properties() { '
kernel.string=Xiaomi 17 Ultra (nezha) | SM8850 | __VARIANT_TITLE__ | __ROOT_BANNER__
do.devicecheck=1
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
device.name1=nezha
device.name2=
device.name3=
device.name4=
device.name5=
supported.versions=
supported.patchlevels=
supported.vendorpatchlevels=
'; } # end properties

### AnyKernel install
## boot shell variables
BLOCK=boot;
IS_SLOT_DEVICE=auto;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;
NO_MAGISK_CHECK=1;

# import functions/variables and setup patching - see for reference (DO NOT REMOVE)
. tools/ak3-core.sh;

ui_print "==============================================";
ui_print " Xiaomi 17 Ultra (nezha / SM8850)";
ui_print " Edition: __VARIANT_TITLE__";
ui_print " Mode: __ROOT_BANNER__";
ui_print " Strictly boot-only (preserves init_boot Root)";
ui_print "==============================================";

sync;
sleep 0.5;
chmod -R 755 "$AKHOME/tools";

# Layer 3 Anti-Brick: Mandatory pre-flash backup of target boot partition ($BLOCK / $SLOT)
SLOT_SUFFIX="${SLOT:-$(getprop ro.boot.slot_suffix 2>/dev/null)}"
if [ -n "${BLOCK:-}" ] && [ -e "$BLOCK" ]; then
    BOOT_DEV="$BLOCK"
else
    BOOT_DEV="/dev/block/by-name/boot${SLOT_SUFFIX}"
    [ -e "$BOOT_DEV" ] || BOOT_DEV="/dev/block/bootdevice/by-name/boot${SLOT_SUFFIX}"
    [ -e "$BOOT_DEV" ] || BOOT_DEV="/dev/block/by-name/boot"
fi

if [ ! -e "$BOOT_DEV" ]; then
    abort "Anti-Brick Abort: Cannot locate target boot block device ($BOOT_DEV)!";
fi

BK_STAMP="$(date +'%Y%m%d-%H%M%S' 2>/dev/null || echo 'backup')"
BK_NAME="nezha_boot${SLOT_SUFFIX}_${BK_STAMP}.img"
BK_DIR_ADB="/data/adb/nezha_backups"
BK_DIR_SD="/sdcard/Download/nezha_backups"

mkdir -p "$BK_DIR_ADB" 2>/dev/null || true
ui_print "Backing up active boot partition (${BOOT_DEV})...";
if ! dd if="$BOOT_DEV" of="${BK_DIR_ADB}/${BK_NAME}" bs=4096 2>/dev/null || [ ! -s "${BK_DIR_ADB}/${BK_NAME}" ]; then
    rm -f "${BK_DIR_ADB}/${BK_NAME}" 2>/dev/null || true
    abort "Anti-Brick Abort: Failed to back up current boot partition! Flash cancelled safely.";
fi
ui_print "  -> Saved: ${BK_DIR_ADB}/${BK_NAME}";

# Keep only the latest 3 backups in /data/adb/nezha_backups
# shellcheck disable=SC2012
ls -1t "$BK_DIR_ADB"/nezha_boot*.img 2>/dev/null | sed -n '4,$p' | while IFS= read -r oldf; do
    rm -f "$oldf" 2>/dev/null || true
done

# Mirror backup to /sdcard/Download/nezha_backups if /sdcard is mounted & writable
if [ -d "/sdcard/Download" ]; then
    mkdir -p "$BK_DIR_SD" 2>/dev/null || true
    if cp -f "${BK_DIR_ADB}/${BK_NAME}" "${BK_DIR_SD}/${BK_NAME}" 2>/dev/null; then
        ui_print "  -> Mirrored: ${BK_DIR_SD}/${BK_NAME}";
        # shellcheck disable=SC2012
        ls -1t "$BK_DIR_SD"/nezha_boot*.img 2>/dev/null | sed -n '4,$p' | while IFS= read -r oldf; do
            rm -f "$oldf" 2>/dev/null || true
        done
    fi
fi

# Strictly boot-only install: replaces kernel Image in active boot partition only.
# Does NOT touch init_boot, vendor_boot, dtbo, vbmeta, super, or any Root modules.
split_boot;
if [ -f "split_img/ramdisk.cpio" ]; then
    unpack_ramdisk;
    write_boot;
else
    flash_boot;
fi
## end boot install

ui_print "Flash complete! Please install NezhaTuner-SM8850-KSU.zip separately in KernelSU/APatch/Magisk Manager.";
