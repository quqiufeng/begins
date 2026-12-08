echo "=== 125 rescue ==="
if fatload mmc 1:1 ${loadaddr} /uEnv.txt; then setenv MMCDEV 1:1; else fatload mmc 0:1 ${loadaddr} /uEnv.txt; setenv MMCDEV 0:1; fi
echo "eMMC = mmc ${MMCDEV}"
env import -t ${loadaddr} ${filesize}
echo "old LINUX=${LINUX} INITRD=${INITRD} FDT=${FDT}"
setenv LINUX /zImage
setenv INITRD /uInitrd
fatload mmc ${MMCDEV} ${loadaddr} ${LINUX}
fatload mmc ${MMCDEV} ${ramdisk_addr_r} ${INITRD}
fatload mmc ${MMCDEV} ${fdt_addr_r} ${FDT}
booti ${loadaddr} ${ramdisk_addr_r} ${fdt_addr_r}
