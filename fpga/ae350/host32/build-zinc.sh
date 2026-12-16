#!/bin/sh
# build-zinc.sh OUT.bin CMI_DIR PROG.byte...: zinc.exe on the AE350 alone. OUT.bin (for
# load.py) is a prompt that loads the given bytecode executables, served from /bin, onto the
# machine, with CMI_DIR's files (not its subdirectories) at /usr/local/lib/ocaml for the
# toplevel. Needs build-runtime.sh and build-ocamlc32.sh done, and XPACK.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
: "${XPACK:?XPACK is the xPack riscv-none-elf-gcc directory}"
: "${SRC:=$HOME/opt/src/ocaml-5.5.0}"
: "${OUT:=$HOME/opt/ae350-runtime}"
: "${MOUNT:=/usr/local/lib/ocaml}"
out=$(readlink -f "$1"); cmis=$(readlink -f "$2"); shift 2
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
python3 -I - "$work" "$cmis" "$MOUNT" "$@" <<'PY'
import os, sys
work, cmis, mount = sys.argv[1:4]
progs = [os.path.abspath(p) for p in sys.argv[4:]]
blob = bytearray()
def add(data):
    off = len(blob)
    blob.extend(data)
    while len(blob) % 4: blob.append(0)
    return off, len(data)
files = []
for p in progs:
    off, n = add(open(p, "rb").read())
    files.append('("/bin/%s", %d, %d)' % (os.path.basename(p), off, n))
if cmis != "/dev/null":
    for name in sorted(os.listdir(cmis)):
        path = os.path.join(cmis, name)
        if os.path.isfile(path):
            off, n = add(open(path, "rb").read())
            files.append('("%s/%s", %d, %d)' % (mount, name, off, n))
with open(work + "/bundle.ml", "w") as f:
    f.write("let files = [|\n  " + ";\n  ".join(files) + " |]\n")
open(work + "/blob.bin", "wb").write(blob)
open(work + "/blob.s", "w").write('    .section .rodata\n    .balign 4\n    .globl blob_data\nblob_data:\n    .incbin "%s/blob.bin"\n' % work)
print("blob: %d bytes, %d files" % (len(blob), len(files)))
PY
cp "$here/link_io.ml" "$here/link.ml" "$here/calls.ml" "$here/prim_ids.ml" "$here/loader.ml" "$here/runner.ml" "$here/zinc32.ml" "$work/"
(cd "$work" && "$OUT/ocamlc-rv32" link_io.ml link.ml calls.ml prim_ids.ml loader.ml runner.ml bundle.ml zinc32.ml -o zinc32.byte)
export PATH="$XPACK/bin:$OUT:$PATH"
riscv32-unknown-elf-gcc -Os -I"$SRC/runtime" -c "$here/../rt/ae350_stubs.c" -o "$work/ae350_stubs.o"
riscv32-unknown-elf-gcc -c "$work/blob.s" -o "$work/blob.o"
EXTRA_OBJS="$work/ae350_stubs.o $work/blob.o ${PROF_OBJ:-}" "$here/../rt/build-image.sh" "$work/zinc32.byte" "$out"
