#!/bin/sh
# Simulate the AE350's byte link (ae350_link.v) under Icarus Verilog.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${TMPDIR:-/tmp}/ae350-link-sim
mkdir -p "$out"
env -u LD_LIBRARY_PATH iverilog -g2012 -o "$out/tb" "$here/tb_link.v" "$here/../ae350_link.v"
exec env -u LD_LIBRARY_PATH vvp "$out/tb"
