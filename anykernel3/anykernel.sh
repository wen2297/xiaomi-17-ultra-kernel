### AnyKernel3 Ramdisk Mod Script
## Xiaomi 17 Ultra (nezha) / SM8850
## android16-6.12 GKI + MiCode popsicle-w-oss + Official KernelSU (NO SUSFS)
## Boot-only safe flasher with ARM64-v8a binaries (SM8850 64-bit-only compatible)

### AnyKernel setup
# global properties
properties() { '
kernel.string=Xiaomi 17 Ultra (nezha) | SM8850 | __VARIANT_TITLE__ | Official KernelSU (No SUSFS)
do.devicecheck=0
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
device.name1=nezha
device.name2=popsicle
device.name3=pandora
device.name4=pudding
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
ui_print " android16-6.12 + MiCode popsicle-w-oss";
ui_print " Official KernelSU (No SUSFS) + Wi-Fi/4G Tuned";
ui_print "==============================================";

# Resolve occasional filesystem I/O latency issues
sync;
chmod -R 755 "$AKHOME/tools";

# Boot-only install: replaces kernel Image in active boot partition only.
# Does NOT touch vendor_boot, dtbo, init_boot, vbmeta, or super.
split_boot;
if [ -f "split_img/ramdisk.cpio" ]; then
    unpack_ramdisk;
    write_boot;
else
    flash_boot;
fi
## end boot install

# Optional: auto-install bundled Nezha SM8850 Adaptive Tuner KSU module if ksud exists
if [ -f "$AKHOME/nezha_tuner.zip" ] && [ -x "/data/adb/ksud" ]; then
    ui_print "Installing Nezha SM8850 Adaptive Tuner v1.3.0 (Wi-Fi + CHT 4G + TW Apps)...";
    /data/adb/ksud module install "$AKHOME/nezha_tuner.zip" || ui_print "Note: You can also install NezhaTuner-SM8850-KSU.zip manually in KernelSU Manager.";
fi
