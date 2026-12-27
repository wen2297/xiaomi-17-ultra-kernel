### AnyKernel3 Ramdisk Mod Script
## Xiaomi 17 Ultra (nezha) / SM8850
## Pure No-KSU android16-6.12 GKI (userspace controlled by NezhaControl ROM)
## Layer 3 Anti-Brick: Strictly boot-only, nezha device-locked, mandatory 1M-block pre-flash boot backup
## NEVER touches init_boot, vendor_boot, dtbo, vbmeta, super, ramdisk, or installs modules during flash.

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
NO_MAGISK_CHECK=1;

# import functions/variables and setup patching (setup_ak resolves $SLOT and $BLOCK)
. tools/ak3-core.sh;

ui_print "==============================================";
ui_print " Xiaomi 17 Ultra (nezha / SM8850)";
ui_print " Edition: __VARIANT_TITLE__";
ui_print " Mode: __ROOT_BANNER__";
ui_print " Strictly boot-only (preserves init_boot Root)";
ui_print "==============================================";

if [ -z "${BLOCK:-}" ] || [ ! -e "$BLOCK" ]; then
    abort "Anti-Brick Abort: Target boot block device ($BLOCK) not found!";
fi

# Layer 3 Anti-Brick: KMI5 / KMI6 generation guard before backup/split_boot/flash_boot
KMI_GEN_FILE="${AKHOME:-${home:-.}}/kmi_gen.txt"
if [ -s "$KMI_GEN_FILE" ]; then
    EXPECTED_KMI="$(tr -d ' \t\r\n' < "$KMI_GEN_FILE" 2>/dev/null || true)"
    CUR_UNAME="$(uname -r 2>/dev/null || true)"
    if [ -n "$EXPECTED_KMI" ]; then
        case "$CUR_UNAME" in
            *android16-5*|*android16-6*)
                case "$CUR_UNAME" in
                    *"$EXPECTED_KMI"*) ;;
                    *)
                        ui_print "! KMI 世代不符：本包僅供 ${EXPECTED_KMI}，裝置目前為 ${CUR_UNAME}，已中止刷入！"
                        abort
                        ;;
                esac
                ;;
        esac
    fi
fi

# Layer 3 Anti-Brick: Mandatory pre-flash backup of resolved target boot partition ($BLOCK)
BK_STAMP="$(date +'%Y%m%d-%H%M%S' 2>/dev/null || echo 'backup')"
BK_NAME="nezha_boot${SLOT:-}_${BK_STAMP}.img"
BK_DIR_ADB="/data/adb/nezha_backups"
BK_DIR_SD="/sdcard/Download/nezha_backups"

mkdir -p "$BK_DIR_ADB" 2>/dev/null || true
ui_print "Backing up active boot partition (${BLOCK})...";
if ! dd if="$BLOCK" of="${BK_DIR_ADB}/${BK_NAME}" bs=1048576 2>/dev/null || [ ! -s "${BK_DIR_ADB}/${BK_NAME}" ]; then
    rm -f "${BK_DIR_ADB}/${BK_NAME}" 2>/dev/null || true
    abort "Anti-Brick Abort: Failed to back up current boot partition! Flash cancelled safely.";
fi
ui_print "  -> Saved: ${BK_DIR_ADB}/${BK_NAME}";

if [ ! -s "${BK_DIR_ADB}/boot_known_good.img" ]; then
    if cp -f "${BK_DIR_ADB}/${BK_NAME}" "${BK_DIR_ADB}/boot_known_good.img" 2>/dev/null; then
        ui_print "  -> Saved permanent baseline: ${BK_DIR_ADB}/boot_known_good.img";
    fi
fi

# Keep only the latest 3 timestamped backups in /data/adb/nezha_backups (never deletes boot_known_good.img)
# shellcheck disable=SC2012
ls -1t "$BK_DIR_ADB"/nezha_boot*.img 2>/dev/null | sed -n '4,$p' | while IFS= read -r oldf; do
    [ "$(basename "$oldf")" = "boot_known_good.img" ] && continue
    rm -f "$oldf" 2>/dev/null || true
done

# Mirror backup to /sdcard/Download/nezha_backups if /sdcard is mounted & writable
if [ -d "/sdcard/Download" ]; then
    mkdir -p "$BK_DIR_SD" 2>/dev/null || true
    if cp -f "${BK_DIR_ADB}/${BK_NAME}" "${BK_DIR_SD}/${BK_NAME}" 2>/dev/null; then
        ui_print "  -> Mirrored: ${BK_DIR_SD}/${BK_NAME}";
        if [ ! -s "${BK_DIR_SD}/boot_known_good.img" ]; then
            if cp -f "${BK_DIR_ADB}/${BK_NAME}" "${BK_DIR_SD}/boot_known_good.img" 2>/dev/null; then
                ui_print "  -> Mirrored permanent baseline: ${BK_DIR_SD}/boot_known_good.img";
            fi
        fi
        # shellcheck disable=SC2012
        ls -1t "$BK_DIR_SD"/nezha_boot*.img 2>/dev/null | sed -n '4,$p' | while IFS= read -r oldf; do
            [ "$(basename "$oldf")" = "boot_known_good.img" ] && continue
            rm -f "$oldf" 2>/dev/null || true
        done
    fi
fi

# Strictly boot-only install: replaces kernel Image in active boot partition only.
split_boot;
flash_boot;
## end boot install

ui_print "Flash complete! Pure boot-only kernel installed (userspace controlled by NezhaControl ROM).";
