#!/bin/sh
# Build what the OCaml toplevel needs to run on the board:
#
#   OUT/ocaml-toplevel.byte   the toplevel, linked from compiler-libs
#                             (tools/toplevel_main.ml)
#   OUT/ocaml/                the standard library with its .cmi files
#                             uncompressed (tools/uncompress_cmi.ml)
#
#   tools/build-toplevel.sh [OUT]      (default: fpga/build-gowin/toplevel)
#
# Use the same opam switch for both: interfaces must match the binary.
# Then run it with
#
#   OCAMLLIB=$PWD/OUT/ocaml \
#     _build/default/bin/zinc.exe run OUT/ocaml-toplevel.byte

set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-$root/fpga/build-gowin/toplevel}
mkdir -p "$out/work"
out=$(cd "$out" && pwd)

cd "$out/work"
cp "$root/tools/uncompress_cmi.ml" .
ocamlfind ocamlopt -package compiler-libs.common -linkpkg \
  uncompress_cmi.ml -o uncompress_cmi.exe

cp "$root/tools/toplevel_main.ml" .
ocamlfind ocamlc -package compiler-libs.toplevel -linkpkg -linkall \
  toplevel_main.ml -o "$out/ocaml-toplevel.byte"

rm -rf "$out/ocaml"
./uncompress_cmi.exe "$(ocamlfind ocamlc -where)" "$out/ocaml"
