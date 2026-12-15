#!/bin/sh
# build-ocamlc32.sh: a bytecode compiler that makes 32-bit programs, for the
# AE350's rv32 runtime (build-runtime.sh has run in the same SRC).
#
#   XPACK=... SRC=~/opt/src/ocaml-5.5.0 OUT=~/opt/ae350-runtime \
#   R32=tools/i686/ocamlrun  fpga/ae350/rt/build-ocamlc32.sh
#
# Why a 32-bit ocamlrun: ocamlc takes its word and int sizes from the runtime
# it runs on (Config.word_size is Sys.word_size). Run on this computer's 64-bit
# ocamlrun it makes 63-bit-int bytecode (a literal like 0x1_0000_0000 compiles,
# and the standard library's interfaces carry 64-bit assumptions); run on a
# 32-bit one it rejects literals that don't fit in 31 bits, as the AE350 would
# silently truncate them. tools/build-ocamlrund-i686.sh builds that ocamlrun
# (OCAML_VERSION=5.5.0, I686_SYSROOT if gcc-multilib isn't installed).
#
# This builds ocamlc and the standard library for it in SRC (only the bytecode
# half of OCaml's "crossopt"; the target has no native back end), and writes
# $OUT/ocamlc-rv32, which compiles with them.
set -eu
: "${XPACK:?XPACK is the xPack riscv-none-elf-gcc directory}"
: "${SRC:=$HOME/opt/src/ocaml-5.5.0}"
: "${OUT:=$HOME/opt/ae350-runtime}"
: "${R32:?R32 is a 32-bit x86 ocamlrun of the same OCaml version}"
R32=$(readlink -f "$R32")
export PATH="$XPACK/bin:$OUT:$PATH"
cd "$SRC"
if ! grep -q '^crossbyte:' Makefile.cross; then
  cat >> Makefile.cross <<'M'

# Added for the AE350 (fpga/ae350/rt/build-ocamlc32.sh): the bytecode compiler and
# standard library for the target, without crossopt's native half. The library is
# compiled by ocamlc running on a 32-bit ocamlrun ($(R32)); the header stub keeps
# the library's launcher executable from needing an operating system.
.PHONY: crossbyte
crossbyte: runtime/libcamlrun.$(A)
	$(MAKE) ocamlc $(CROSS_COMPILER_OVERRIDES)
	$(MAKE) library $(CROSS_OVERRIDES) OCAMLRUN=$(R32) NEW_OCAMLRUN=$(R32) HEADERLIBS=$(HDRSTUB)
M
fi
printf 'int execvp(const char *f, char *const a[]) { (void)f; (void)a; return -1; }\nchar *dirname(char *p) { (void)p; return (char *)"."; }\n' > "$OUT/hdrstub.c"
riscv32-unknown-elf-gcc -c "$OUT/hdrstub.c" -o "$OUT/hdrstub.o"
rm -f stdlib/*.cm* stdlib/*.cma stdlib/*.a stdlib/*.o stdlib/*.exe stdlib/camlheader* 2>/dev/null || true
make crossbyte R32="$R32" HDRSTUB="$OUT/hdrstub.o" -j"$(nproc)" > make-crossbyte.out
cat > "$OUT/ocamlc-rv32" <<W
#!/bin/sh
exec $R32 $SRC/ocamlc -nostdlib -I $SRC/stdlib "\$@"
W
chmod +x "$OUT/ocamlc-rv32"
echo "ocamlc-rv32: $OUT/ocamlc-rv32"
