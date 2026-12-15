#!/bin/sh
# build-runtime.sh: OCaml 5.5.0's bytecode runtime (libcamlrun.a) for the AE350's
# rv32 core, with newlib from xPack's riscv-none-elf-gcc.
#
#   XPACK=~/opt/xpack-riscv/xpack-riscv-none-elf-gcc-15.2.0-1 \
#   SRC=~/opt/src/ocaml-5.5.0 OUT=~/opt/ae350-runtime fpga/ae350/rt/build-runtime.sh
#
# SRC is a checkout of OCaml's tag 5.5.0, the version of the OCaml installed on
# this computer (a cross-compile needs the same one). OUT gets the compiler
# wrapper, the shim libraries and headers, and runtime/libcamlrun.a is left in SRC.
#
# The core has no operating system, no threads and no atomic instructions it
# can trust (the A extension's work only on cached lines), so: -march=rv32imc
# (atomics become library calls, atomic_shim.c), one thread (pthread_shim.c),
# and stub headers for the few system interfaces the runtime wants (include/).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
: "${XPACK:?XPACK is the xPack riscv-none-elf-gcc directory}"
: "${SRC:?SRC is an OCaml 5.5.0 checkout}"
: "${OUT:=$HOME/opt/ae350-runtime}"
export PATH="$XPACK/bin:$PATH"
mkdir -p "$OUT/lib" "$OUT/include"
cp -r "$here/include/." "$OUT/include/"
for f in atomic_shim pthread_shim; do
  riscv-none-elf-gcc -march=rv32imc_zicsr -mabi=ilp32 -Os -Wall -Wextra \
    -D_POSIX_THREADS=200809L -D_GNU_SOURCE -c "$here/$f.c" -o "$OUT/$f.o"
done
rm -f "$OUT/lib/libatomic.a" "$OUT/lib/libpthread.a"
riscv-none-elf-ar rcs "$OUT/lib/libatomic.a" "$OUT/atomic_shim.o"
riscv-none-elf-ar rcs "$OUT/lib/libpthread.a" "$OUT/pthread_shim.o"
# autoconf's pthread probes pass -pthread and friends, which this GCC lacks.
cat > "$OUT/riscv32-unknown-elf-gcc" <<W
#!/bin/sh
link=1; args=
for a in "\$@"; do
  case "\$a" in
    -pthread|-pthreads|-mthreads|-mt|--thread-safe) ;;
    -c|-S|-E) link=0; args="\$args \$a" ;;
    *) args="\$args \$a" ;;
  esac
done
extra=
[ \$link = 1 ] && extra="-lpthread -latomic"
eval exec riscv-none-elf-gcc -march=rv32imc_zicsr -mabi=ilp32 --specs=nosys.specs -D_REENTRANT -D_POSIX_THREADS=200809L -D_POSIX_TIMEOUTS=200809L -D_UNIX98_THREAD_MUTEX_ATTRIBUTES=1 -I$OUT/include -L$OUT/lib \$args \$extra
W
for t in ar ranlib ld as nm objcopy strip size; do
  printf '#!/bin/sh\nexec riscv-none-elf-%s "$@"\n' $t > "$OUT/riscv32-unknown-elf-$t"
done
chmod +x "$OUT"/riscv32-unknown-elf-*
export PATH="$OUT:$PATH"
cd "$SRC"
git clean -fdxq
./configure --build=x86_64-pc-linux-gnu --host=x86_64-pc-linux-gnu --target=riscv32-unknown-elf \
  --disable-native-compiler --disable-shared --disable-ocamldoc --disable-ocamltest \
  --disable-debugger --disable-unix-lib --disable-str-lib --disable-systhreads \
  --disable-instrumented-runtime --without-zstd > configure.out
make -j"$(nproc)" runtime/libcamlrun.a > make-runtime.out
riscv-none-elf-size "$SRC/runtime/libcamlrun.a" | tail -1
echo "libcamlrun.a: $SRC/runtime/libcamlrun.a"
