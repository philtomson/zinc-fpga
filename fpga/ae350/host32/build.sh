#!/bin/sh
# build.sh PROG.byte OUT.bin: probe.ml with PROG's load packets inside, as an image for
# load.py. Needs zinc built (dune build bin/zinc.exe), XPACK, and build-runtime.sh and
# build-ocamlc32.sh done.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
: "${XPACK:?XPACK is the xPack riscv-none-elf-gcc directory}"
: "${SRC:=$HOME/opt/src/ocaml-5.5.0}"
: "${OUT:=$HOME/opt/ae350-runtime}"
byte=$(readlink -f "$1"); out=$(readlink -f "$2")
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
"$root/_build/default/bin/zinc.exe" image "$byte" "$work/prog.pk" > /dev/null
python3 -I - "$work/prog.pk" "$work/image_data.ml" <<'PY'
import sys
pk, out = sys.argv[1], sys.argv[2]
data = open(pk, "rb").read()
lines = []
with open(pk + ".prims") as f:
    for l in f:
        pc, n, name = l.split()
        lines.append('(%s, %s, "%s")' % (pc, n, name))
with open(out, "w") as f:
    f.write("let packets = \"" + "".join("\\x%02x" % b for b in data) + "\"\n")
    f.write("let prims = [\n  " + ";\n  ".join(lines) + " ]\n")
PY
cp "$here/link_io.ml" "$here/link.ml" "$here/calls.ml" "$here/runner.ml" "$here/probe.ml" "$work/"
(cd "$work" && "$OUT/ocamlc-rv32" link_io.ml link.ml calls.ml runner.ml image_data.ml probe.ml -o probe.byte)
export PATH="$XPACK/bin:$OUT:$PATH"
riscv32-unknown-elf-gcc -Os -I"$SRC/runtime" -c "$here/../rt/ae350_stubs.c" -o "$work/ae350_stubs.o"
EXTRA_OBJS="$work/ae350_stubs.o" "$here/../rt/build-image.sh" "$work/probe.byte" "$out"
