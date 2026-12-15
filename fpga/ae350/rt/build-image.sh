#!/bin/sh
# build-image.sh PROG.byte OUT.bin: link ocamlrun for the AE350 with the bytecode
# program PROG.byte inside it, as the one file it can open; OUT.bin is loaded at
# address 0 by the boot ROM (load.py). build-runtime.sh must have run first.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
prog=$(readlink -f "$1"); out=$2
: "${XPACK:?XPACK is the xPack riscv-none-elf-gcc directory}"
: "${SRC:=$HOME/opt/src/ocaml-5.5.0}"
: "${OUT:=$HOME/opt/ae350-runtime}"
export PATH="$XPACK/bin:$OUT:$PATH"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
CC=riscv32-unknown-elf-gcc
$CC -Os -Wall -Wextra ${CFLAGS:-} -c "$here/platform.c" -o "$work/platform.o"
$CC -c "$here/crt0_ddr.S" -o "$work/crt0.o"
printf '    .section .progdata, "a"\n    .incbin "%s"\n' "$prog" > "$work/prog.s"
$CC -c "$work/prog.s" -o "$work/prog.o"
$CC -nostartfiles -T "$here/link_ddr.ld" ${LDFLAGS:-} -Wl,--gc-sections -Wl,-Map,"$work/map" -o "$work/ocamlrun.elf" \
  "$work/crt0.o" "$work/platform.o" "$work/prog.o" \
  "$SRC/runtime/main.b.o" "$SRC/runtime/prims.o" "$SRC/runtime/libcamlrun.a" -lm
riscv-none-elf-objcopy -O binary "$work/ocamlrun.elf" "$out"
cp "$work/ocamlrun.elf" "${out%.bin}.elf"; cp "$work/map" "${out%.bin}.map"
riscv-none-elf-size "$work/ocamlrun.elf"
