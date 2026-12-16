#!/bin/bash
# Hardcaml -> Verilog -> Gowin (gw_sh) bitstream -> Tang board.
#
#   fpga/gowin.sh tang_bram            generate, build and program
#   fpga/gowin.sh tang_bram --no-load  generate and build only
#
# tang_ddr_ae350 is tang_ddr with the chip's hard RISC-V beside it (fpga/ae350);
# it also needs a RISC-V gcc.
#
# Constraints come from fpga/tang.cst + fpga/tang.sdc. The Gowin
# environment (LD_LIBRARY_PATH etc.) is set only for the gw_sh process:
# exporting it in your shell breaks openFPGALoader.
#
# NOTE: the board's BL616 "USB Debugger" UART channel often comes up
# silent after a flash (the FPGA->host direction especially). If the
# host tool can't ping the board, unplug/replug the MCU USB-C cable
# and re-run this script: replugging power-cycles the board, so the
# bitstream must be loaded again afterwards.
#
# Bitstreams are loaded into the FPGA's configuration SRAM, which is
# lost at power-off.

set -eu

here=$(cd "$(dirname "$0")" && pwd)
design=${1:?usage: $0 DESIGN [--no-load]}
shift
root=$(dirname "$here")
out=$here/build-gowin/$design

: "${GOWIN_HOME:=$HOME/tools/gowin}"

mkdir -p "$out"

# tang_ddr_ae350 generates the same machine as tang_ddr.
machine=${design%_ae350}

echo "== Generating Verilog"
if command -v day10 >/dev/null 2>&1; then
  (cd "$root" && day10 exec . -- dune exec --no-print-directory -- bin/generate.exe "$machine") \
    > "$out/top.v"
else
  (cd "$root" && eval "$(opam env --switch 5.5.0)" >/dev/null 2>&1 \
    && dune exec --no-print-directory -- bin/generate.exe "$machine") \
    > "$out/top.v"
fi

case "$design" in
  tang_ddr|tang_ddr_ae350)
    # Generated vendor IP (not redistributable, so not in this repo).
    : "${TANG_DDR_IP:=$root/../bitnet-kv260/hardware/tang/board/ip}"
    # Winning vendor P&R recipe (the only one of many attempts that
    # routed this design): place/route options 0/0 and this source
    # order (wrapper, sdc, generated top, IP, cst last). Gowin P&R
    # is deterministic but sensitive to both; override with
    # PLACE_OPT/ROUTE_OPT in the environment.
    : "${PLACE_OPT:=0}"
    : "${ROUTE_OPT:=0}"
    export PLACE_OPT ROUTE_OPT
    SRCS="$here/tang_ddr_top.v:$here/tang_ddr.sdc:$out/top.v"
    SRCS="$SRCS:$TANG_DDR_IP/ddr3_memory_interface/ddr3_memory_interface.v"
    SRCS="$SRCS:$TANG_DDR_IP/gowin_pll/gowin_pll.v:$TANG_DDR_IP/gowin_pll/gowin_pll_mod.v:$TANG_DDR_IP/gowin_pll/pll_init.v"
    SRCS="$SRCS:$here/tang_ddr.cst"
    if [ "$design" = tang_ddr_ae350 ]; then
      ae=$here/ae350
      "$ae/build_rom.sh" "$out"
      { echo '`define ZINC_AE350'; cat "$here/tang_ddr_top.v"; } > "$out/wrapper.v"
      sed "s#\"alive.hex\"#\"$out/alive.hex\"#" "$ae/ae350_side.v" > "$out/ae350_side.v"
      cat "$here/tang_ddr.sdc" "$ae/ae350.sdc" > "$out/all.sdc"
      grep -v "ddr_cmd_en_lut\|ddr_wr_data_en_lut" "$here/tang_ddr.cst" | cat - "$ae/ae350.cst" > "$out/all.cst"   # those two LUTs are the arbiter's here
      SRCS="$out/wrapper.v:$out/ae350_side.v:$ae/ae350_axil.v:$ae/ae350_link.v:$ae/ddr3_share.v:$ae/ae350_ddr3_ahb.v:$out/all.sdc:$out/top.v"
      SRCS="$SRCS:$TANG_DDR_IP/ddr3_memory_interface/ddr3_memory_interface.v"
      SRCS="$SRCS:$TANG_DDR_IP/gowin_pll/gowin_pll.v:$TANG_DDR_IP/gowin_pll/gowin_pll_mod.v:$TANG_DDR_IP/gowin_pll/pll_init.v"
      SRCS="$SRCS:$out/all.cst"
    fi
    ;;
  *)
    SRCS="$out/top.v:$here/tang.cst:$here/tang.sdc"
    ;;
esac

echo "== Gowin"
if ! (cd "$out" \
    && LD_PRELOAD=/lib64/libfreetype.so.6 \
       QT_QPA_PLATFORM=minimal \
       QT_PLUGIN_PATH="$GOWIN_HOME/IDE/plugins/qt" \
       LD_LIBRARY_PATH="$GOWIN_HOME/IDE/lib" \
       NAME="$design" TOP=top \
       SRC="$SRCS" \
       timeout 7200 "$GOWIN_HOME/IDE/bin/gw_sh" "$here/gowin_build.tcl" \
       > gowin.log 2>&1); then
  tail -50 "$out/gowin.log"
  exit 1
fi
grep -q BUILD_DONE "$out/gowin.log" || { tail -50 "$out/gowin.log"; exit 1; }

echo "== Timing (Gowin does not fail the build on negative slack)"
python3 "$here/timing_summary.py" "$out/$design/impl/pnr/${design}_tr_content.html" || true

if [ "${1:-}" = "--no-load" ]; then
  exit 0
fi

echo "== Programming the board"
env -u LD_LIBRARY_PATH -u LD_PRELOAD \
  openFPGALoader -b tangmega138k "$out/$design/impl/pnr/$design.fs"
