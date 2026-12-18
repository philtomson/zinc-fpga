#!/bin/sh
# build-sdboot.sh OUT.bin: sdboot.c (boot from the SD card) as an image for rt/load.py.
# XPACK is the xPack riscv-none-elf-gcc directory.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
: "${XPACK:?XPACK is the xPack riscv-none-elf-gcc directory}"
out=$(readlink -f "$1")
gcc="$XPACK/bin/riscv-none-elf-gcc"
objcopy="$XPACK/bin/riscv-none-elf-objcopy"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
flags="-march=rv32imc_zicsr -mabi=ilp32 -nostdlib -nostartfiles -Wl,--build-id=none"
sed 's/ORIGIN = 0x00000000, LENGTH = 128M/ORIGIN = 0x07000000, LENGTH = 15M/' "$here/link_ddr.ld" > "$work/high.ld"
grep -q 'ORIGIN = 0x07000000' "$work/high.ld"
"$gcc" $flags -Os -ffreestanding -Wall -Wextra -Wl,--gc-sections -T "$work/high.ld" \
    -o "$work/sdboot.elf" "$here/crt0_ddr.S" "$here/sdboot.c"
"$objcopy" -O binary "$work/sdboot.elf" "$work/sdboot_high.bin"
"$gcc" $flags -Wl,-Ttext=0 -I "$work" -Wa,-I"$work" -o "$work/stub.elf" "$here/sdstub.S"
"$objcopy" -O binary "$work/stub.elf" "$out"
ls -l "$out"
