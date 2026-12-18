#!/bin/sh
# build_rom.sh OUTDIR: compile alive.c into OUTDIR/alive.hex, the AE350's boot ROM.
# CROSS is the compiler prefix; any RISC-V gcc that takes -march=rv32im will do.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=$1
: "${CROSS:=riscv64-linux-gnu-}"
${CROSS}gcc -march=rv32im_zicsr -mabi=ilp32 -Os -ffreestanding -nostdlib -nostartfiles \
    -static -no-pie -fno-pic -msmall-data-limit=0 -Wall -Wextra -Wl,--build-id=none \
    -T "$here/link.ld" -o "$out/alive.elf" "$here/crt0.S" "$here/alive.c"
${CROSS}objcopy -O binary "$out/alive.elf" "$out/alive.bin"
# one word a line, filled to the ROM's 1024 words with "j ."
python3 -I -c '
import struct, sys
b = open(sys.argv[1], "rb").read()
b += bytes(-len(b) % 4)
w = list(struct.unpack("<%dI" % (len(b) // 4), b))
assert len(w) <= 1024, "program larger than the 4 KB ROM"
print("\n".join("%08x" % x for x in w + [0x6F] * (1024 - len(w))))
' "$out/alive.bin" > "$out/alive.hex"
