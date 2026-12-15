#!/bin/sh
# Simulate the DDR3 arbiter (ddr3_share.v) with the real bridge and the
# AE350's AHB master against a fake IP, under Verilator:
#
#   fpga/ae350/sim/run.sh [SEED [READY% [CYCLES]]]
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=$root/_build/ddr3-share-sim
cd "$root"
eval "$(opam env --switch 5.5.0 --set-switch)"
dune build bin/generate.exe
mkdir -p "$out"
./_build/default/bin/generate.exe ddr3_bridge > "$out/ddr3_bridge.v"
env -u LD_LIBRARY_PATH verilator --cc --exe --build -j 8 -O2 -Wno-fatal \
  --x-assign 0 --x-initial 0 --top-module tb_top -Mdir "$out/obj" \
  "$here/tb_top.v" "$out/ddr3_bridge.v" "$here/../ddr3_share.v" "$here/../ae350_ddr3_ahb.v" \
  "$here/tb.cpp" -o tb > "$out/verilate.log" 2>&1 || { tail -30 "$out/verilate.log"; exit 1; }
exec "$out/obj/tb" "$@"
