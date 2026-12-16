#!/usr/bin/env python3 -I
"""gen_prims.py PROG.byte RUNTIME_DIR: print a prims.c for ocamlrun whose primitive
table is the runtime's plus whatever PROG.byte uses that the runtime lacks (the C
stubs of libraries such as Base, which are linked in as extra objects)."""
import re, struct, sys

prog, runtime = sys.argv[1], sys.argv[2]
data = open(prog, "rb").read()
# the trailer: section descriptors (name, length), their count, and the magic
count = struct.unpack(">I", data[-16:-12])[0]
pos = len(data) - 16 - 8 * count
sections = []
for i in range(count):
    name, length = struct.unpack(">4sI", data[pos + 8 * i:pos + 8 * i + 8])
    sections.append((name.decode(), length))
end = len(data) - 16 - 8 * count
offsets = {}
for name, length in reversed(sections):
    end -= length
    offsets[name] = (end, length)
start, length = offsets["PRIM"]
used = [p for p in data[start:start + length].decode().split("\0") if p]
have = [l.strip() for l in open(runtime + "/primitives") if l.strip()]
extra = sorted(set(used) - set(have))
prims = sorted(set(have) | set(extra))
src = open(runtime + "/prims.c").read()
head = src[:src.index("const c_primitive caml_builtin_cprim[]")]
tail = src[src.index("const enum caml_byte_program_mode"):]
out = [head]
out += ["CAMLextern value %s();\n" % p for p in extra]
out.append("\nconst c_primitive caml_builtin_cprim[] = {\n")
out += ["  (c_primitive) %s,\n" % p for p in prims]
out.append("  0 };\n\nconst char * const caml_names_of_builtin_cprim[] = {\n")
out += ['  "%s",\n' % p for p in prims]
out.append("  0 };\n\n" + tail)
sys.stdout.write("".join(out))
sys.stderr.write("primitives the runtime lacks: %s\n" % " ".join(extra))
