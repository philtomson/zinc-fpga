#!/bin/bash
# Build the reference runtime: OCaml 5.5.2's ocamlrund for 32-bit x86, static.
#
# The ZINC core is a 32-bit OCaml machine, so its reference must be too: a
# 64-bit ocamlrund reports Sys.word_size = 64, int_size = 63 and so on, and
# the standard library stores values derived from them. The binary is static
# so that it runs inside the day10 container, which has no 32-bit libc.
#
# Needs gcc-multilib (glibc-devel.i686 and glibc-static.i686), or I686_SYSROOT: a
# directory with those packages unpacked (dnf download --arch=i686 glibc-devel
# glibc-static glibc; rpm2cpio X.rpm | cpio -idm), for when they can't be installed.
# OCAML_VERSION overrides the version (5.5.0 matches the compiler in the opam
# switch, which the cross bytecode compiler in fpga/ae350/rt needs).
# Output: tools/i686/ocamlrund (and ocamlrun).

set -euo pipefail

version=${OCAML_VERSION:-5.5.2}
here=$(cd "$(dirname "$0")" && pwd)
src=${SRC:-$HOME/opt/src/ocaml-$version-i686}
m32="-m32"
if [ -n "${I686_SYSROOT:-}" ]; then
  m32="-m32 -I$I686_SYSROOT/usr/include -B$I686_SYSROOT/usr/lib -L$I686_SYSROOT/usr/lib"
fi

if [ ! -d "$src" ]; then
  git clone -q --depth 1 --branch "$version" https://github.com/ocaml/ocaml.git "$src"
fi
cd "$src"

./configure --host=i686-pc-linux-gnu CC="gcc $m32" AS="as --32" ASPP="gcc $m32 -c" \
  PARTIALLD="ld -r -melf_i386" LDFLAGS="-static" \
  --disable-native-compiler --disable-ocamldoc --disable-ocamltest \
  --disable-debugger --without-zstd > configure.out

# glibc 2.39's 32-bit static libm exports fmod only as a compat symbol, which a
# static link can't use; the implementation, __ieee754_fmod, is exported.
cat > fmod_shim.c <<'C'
double __ieee754_fmod(double, double);
double fmod(double x, double y) { return __ieee754_fmod(x, y); }
C
gcc $m32 -O2 -c fmod_shim.c -o fmod_shim.o
sed -i "s|^BYTECCLIBS=|BYTECCLIBS= $PWD/fmod_shim.o |" Makefile.config

make -j"$(nproc)" runtime/ocamlrun runtime/ocamlrund > make-runtime.out
mkdir -p "$here/i686"
cp runtime/ocamlrun runtime/ocamlrund "$here/i686/"
file "$here/i686/ocamlrund"
