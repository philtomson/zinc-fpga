#!/bin/sh
# build-linkrun.sh PROG.pk OUT.bin: linkrun.c with the packets PROG.pk (from
# `zinc image`) inside, as a DDR3 image for rt/load.py. XPACK is the xPack
# riscv-none-elf-gcc directory.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
: "${XPACK:?XPACK is the xPack riscv-none-elf-gcc directory}"
pk=$(readlink -f "$1")
out=$(readlink -f "$2")
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT
# the table of C call sites: "pc nargs name" a line, as a C array
{ echo "static const struct { uint32_t pc, nargs; const char *name; } prims[] = {"
  awk '{ printf "    { %s, %s, \"%s\" },\n", $1, $2, $3 }' "$pk.prims"
  echo "};"
  echo "#define NPRIMS (sizeof prims / sizeof prims[0])"
} > "$work/prims.h"
printf '    .section .progdata, "a"\n    .incbin "%s"\n' "$pk" > "$work/prog.s"
gcc="$XPACK/bin/riscv-none-elf-gcc"
"$gcc" -march=rv32imc_zicsr -mabi=ilp32 -c "$work/prog.s" -o "$work/prog.o"
"$gcc" -march=rv32imc_zicsr -mabi=ilp32 -Os -ffreestanding -nostdlib -nostartfiles -Wall -Wextra \
    -Wl,--gc-sections -Wl,--build-id=none -I"$work" -T "$here/link_ddr.ld" \
    -o "${out%.bin}.elf" "$here/crt0_ddr.S" "$here/linkrun.c" "$work/prog.o"
"$XPACK/bin/riscv-none-elf-objcopy" -O binary "${out%.bin}.elf" "$out"
ls -l "$out"
