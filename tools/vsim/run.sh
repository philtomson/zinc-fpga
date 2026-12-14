#!/bin/sh
# Run a bytecode program on the whole machine (core and caches) under
# Verilator. Host calls are serviced on this computer, with its files.
#
#   tools/vsim/run.sh PROGRAM.byte [< input]
#
# CACHE_BITS sets log2 of the number of 8-word lines per cache (default
# 10, as on the Tang board). The simulation stops at the first
# instruction outside the code and prints the last few thousand.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
prog=${1:?usage: $0 PROGRAM.byte}
bits=${CACHE_BITS:-10}
out=$root/_build/vsim-$bits

cd "$root"
eval "$(opam env --switch 5.5.0 --set-switch)"
dune build tools/vsim/gen_machine.exe tools/vsim/host.exe
mkdir -p "$out"
./_build/default/tools/vsim/gen_machine.exe "$bits" > "$out/zmachine.v.new"
if ! cmp -s "$out/zmachine.v.new" "$out/zmachine.v" \
  || [ "$here/sim.cpp" -nt "$out/obj/zsim" ]; then
  mv "$out/zmachine.v.new" "$out/zmachine.v"
  env -u LD_LIBRARY_PATH verilator --cc --exe --build -j 8 -O3 \
    --x-assign 0 --x-initial 0 -Wno-fatal -CFLAGS -O2 --top-module zmachine \
    -Mdir "$out/obj" "$out/zmachine.v" "$here/sim.cpp" -o zsim > "$out/verilate.log" 2>&1 \
    || { cat "$out/verilate.log"; exit 1; }
fi
exec ./_build/default/tools/vsim/host.exe "$prog" "$out/obj/zsim"
