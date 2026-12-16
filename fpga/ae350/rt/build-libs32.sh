#!/bin/sh
# build-libs32.sh OUTDIR: Base, Sexplib0 and Stdio for the AE350's 32-bit bytecode
# (OUTDIR/*.cma, *.cmi) and the C stubs they need (OUTDIR/cobj/*.o), to be given to
# build-image.sh as EXTRA_OBJS:
#
#   ocamlc-rv32 -I OUTDIR sexplib0.cma shadow_stdlib.cma base_internalhash_types.cma \
#       ocaml_intrinsics_kernel.cma base.cma stdio.cma prog.ml -o prog.byte
#   EXTRA_OBJS="OUTDIR/cobj/*.o" build-image.sh prog.byte prog.bin
#
# Needs build-ocamlc32.sh and build-runtime.sh done, XPACK set, and the opam switch.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
: "${XPACK:?XPACK is the xPack riscv-none-elf-gcc directory}"
: "${SRC:=$HOME/opt/src/ocaml-5.5.0}"
: "${OUT:=$HOME/opt/ae350-runtime}"
out=$(mkdir -p "$1" && cd "$1" && pwd)
python3 "$here/build-libs32.py" "$out" sexplib0 shadow_stdlib internalhash intrinsics base stdio
mkdir -p "$out/cobj"
sources=$HOME/.opam/5.5.0/.opam-switch/sources
cc="$XPACK/bin/riscv-none-elf-gcc -march=rv32imc_zicsr -mabi=ilp32 -Os -ffreestanding -I$SRC/runtime -I$OUT/include"
for f in "$sources"/base.v0.17.3/src/am_testing.c "$sources"/base.v0.17.3/src/bytes_stubs.c \
         "$sources"/base.v0.17.3/src/exn_stubs.c "$sources"/base.v0.17.3/src/hash_stubs.c \
         "$sources"/base.v0.17.3/src/int_math_stubs.c "$sources"/base.v0.17.3/src/obj_stubs.c \
         "$sources"/base.v0.17.3/hash_types/src/internalhash_stubs.c \
         "$sources"/ocaml_intrinsics_kernel.v0.17.2/src/conditional_stubs.c \
         "$sources"/ocaml_intrinsics_kernel.v0.17.2/src/int_stubs.c \
         "$sources"/ocaml_intrinsics_kernel.v0.17.2/src/float_stubs.c; do
  $cc -I"$sources/base.v0.17.3/hash_types/src" -c "$f" -o "$out/cobj/$(basename "$f" .c).o"
done
echo "libraries in $out, stubs in $out/cobj"
