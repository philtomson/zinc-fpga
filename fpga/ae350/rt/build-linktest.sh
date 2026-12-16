#!/bin/sh
# build-linktest.sh OUT.bin: linktest.c as a DDR3 image for rt/load.py.
# XPACK is the xPack riscv-none-elf-gcc directory.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
: "${XPACK:?XPACK is the xPack riscv-none-elf-gcc directory}"
out=$(readlink -f "$1")
gcc="$XPACK/bin/riscv-none-elf-gcc"
"$gcc" -march=rv32imc_zicsr -mabi=ilp32 -Os -ffreestanding -nostdlib -nostartfiles -Wall -Wextra ${CFLAGS:-} \
    -Wl,--gc-sections -Wl,--build-id=none -T "$here/link_ddr.ld" \
    ${ASFLAGS:-} -o "${out%.bin}.elf" "$here/crt0_ddr.S" "$here/linktest.c"
"$XPACK/bin/riscv-none-elf-objcopy" -O binary "${out%.bin}.elf" "$out"
ls -l "$out"
