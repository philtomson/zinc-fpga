#!/bin/sh
# build-toplevel.sh TOPLEVEL.byte CMI_DIR OUT.bin: the OCaml toplevel on the AE350 alone.
# OUT.bin (for load.py) holds the host code (top.ml) and a blob: the machine's load packets
# for TOPLEVEL.byte, its SYMB and CRCS sections, and CMI_DIR's files (not its subdirectories),
# served read-only as /usr/local/lib/ocaml/NAME. Needs zinc built (dune build bin/zinc.exe),
# XPACK, and build-runtime.sh and build-ocamlc32.sh done.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
: "${XPACK:?XPACK is the xPack riscv-none-elf-gcc directory}"
: "${SRC:=$HOME/opt/src/ocaml-5.5.0}"
: "${OUT:=$HOME/opt/ae350-runtime}"
: "${MOUNT:=/usr/local/lib/ocaml}"
byte=$(readlink -f "$1"); cmis=$(readlink -f "$2"); out=$(readlink -f "$3")
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
"$root/_build/default/bin/zinc.exe" image "$byte" "$work/prog.pk" > "$work/zinc.out"
python3 -I - "$work" "$cmis" "$MOUNT" <<'PY'
import os, re, sys
work, cmis, mount = sys.argv[1:4]
pk = work + "/prog.pk"
code_words = int(re.search(r"(\d+) code words", open(work + "/zinc.out").read()).group(1))
blob = bytearray()
def add(data):
    off = len(blob)
    blob.extend(data)
    while len(blob) % 4: blob.append(0)
    return off, len(data)
packets = open(pk, "rb").read()
_, packets_len = add(packets)
symb_off, symb_len = add(open(pk + ".SYMB", "rb").read())
crcs_off, crcs_len = add(open(pk + ".CRCS", "rb").read())
files = []
for name in sorted(os.listdir(cmis)):
    path = os.path.join(cmis, name)
    if os.path.isfile(path):
        off, n = add(open(path, "rb").read())
        files.append('("%s/%s", %d, %d)' % (mount, name, off, n))
prims = []
for l in open(pk + ".prims"):
    pc, n, name = l.split()
    prims.append('(%s, %s, "%s")' % (pc, n, name))
names = ['"%s"' % l.strip() for l in open(pk + ".primnames") if l.strip()]
with open(work + "/bundle.ml", "w") as f:
    f.write("let packets_len = %d\n" % packets_len)
    f.write("let symb_off = %d\nlet symb_len = %d\nlet crcs_off = %d\nlet crcs_len = %d\n" % (symb_off, symb_len, crcs_off, crcs_len))
    f.write("let code_words = %d\n" % code_words)
    f.write("let files = [|\n  " + ";\n  ".join(files) + " |]\n")
    f.write("let prim_names = [|\n  " + ";\n  ".join(names) + " |]\n")
    f.write("let prims = [\n  " + ";\n  ".join(prims) + " ]\n")
open(work + "/blob.bin", "wb").write(blob)
open(work + "/blob.s", "w").write('    .section .rodata\n    .balign 4\n    .globl blob_data\nblob_data:\n    .incbin "%s/blob.bin"\n' % work)
print("blob: %d bytes (%d packets), %d files" % (len(blob), packets_len, len(files)))
PY
cp "$here/link_io.ml" "$here/link.ml" "$here/calls.ml" "$here/runner.ml" "$here/top.ml" "$work/"
(cd "$work" && "$OUT/ocamlc-rv32" link_io.ml link.ml calls.ml runner.ml bundle.ml top.ml -o top.byte)
export PATH="$XPACK/bin:$OUT:$PATH"
riscv32-unknown-elf-gcc -Os -I"$SRC/runtime" -c "$here/../rt/ae350_stubs.c" -o "$work/ae350_stubs.o"
riscv32-unknown-elf-gcc -c "$work/blob.s" -o "$work/blob.o"
EXTRA_OBJS="$work/ae350_stubs.o $work/blob.o" "$here/../rt/build-image.sh" "$work/top.byte" "$out"
