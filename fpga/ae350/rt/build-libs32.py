#!/usr/bin/env python3
"""build-libs32.py OUTDIR [sexplib0] [shadow_stdlib] [internalhash] [intrinsics] [base] [stdio]

Compile OCaml libraries from their installed sources (the opam switch's lib
directory) with the 32-bit bytecode compiler, ocamlc-rv32 (build-ocamlc32.sh),
the way dune would: an alias module LIB__ opened by every other module, which is
named LIB__Mod. Writes LIB.cma and the .cmi files to OUTDIR. Base, Sexplib0 and
Stdio need no ppx and compile as they are; their C stubs are built by
build-libs32.sh, and gen_prims.py puts them in the runtime's primitive table.
Run with the opam switch's ocamlfind on PATH."""
import os, re, subprocess, sys, shutil

RV = os.path.expanduser("~/opt/ae350-runtime/ocamlc-rv32")
LIB = os.path.expanduser("~/.opam/5.5.0/lib")
OUT = sys.argv[1]
os.makedirs(OUT, exist_ok=True)

def run(*a, **k):
    r = subprocess.run(a, capture_output=True, text=True, **k)
    if r.returncode:
        print("FAILED:", " ".join(a)); print(r.stdout[-1500:], r.stderr[-3000:]); sys.exit(1)
    return r.stdout

def deps(path, known):
    out = run("ocamlfind", "ocamldep", "-modules", "-one-line", path)
    names = out.split(":", 1)[1].split()
    return {n for n in names if n in known}

def build(lib, srcdir, alias_name=None, main=None, files=None, include=(), skip=()):
    """lib: e.g. 'base'; modules are the .ml files in srcdir (or `files`)."""
    mods = {}
    for f in sorted(os.listdir(srcdir)) if files is None else files:
        m = re.match(r"^(.*)\.ml$", f)
        if not m or m.group(1) in skip: continue
        mods[m.group(1)] = f
    Lib = lib[0].upper() + lib[1:]
    alias = lib + "__"
    main = main or lib
    inc = ["-I", OUT] + [x for i in include for x in ("-I", i)]
    flags = ["-w", "-a", "-g"] + inc
    cmos = []
    has_alias = alias in mods
    if has_alias:
        del mods[alias]
        srcs = os.path.join(srcdir, alias + ".ml")
    elif len(mods) > 1 and main in mods:
        # dune's generated alias module
        srcs = os.path.join(OUT, alias + ".ml")
        with open(srcs, "w") as f:
            for m in sorted(mods):
                if m != main: f.write("module %s = %s__%s\n" % (m[0].upper() + m[1:], Lib, m[0].upper() + m[1:]))
        has_alias = True
    else:
        srcs = None
    if has_alias:
        run(RV, "-c", "-no-alias-deps", "-w", "-49", *inc, "-o", os.path.join(OUT, alias + ".cmo"), "-impl", srcs)
        cmos.append(os.path.join(OUT, alias + ".cmo"))
    known = {m[0].upper() + m[1:]: m for m in mods}
    order, seen = [], set()
    def visit(m):
        if m in seen: return
        seen.add(m)
        for ext in (".mli", ".ml"):
            p = os.path.join(srcdir, m + ext)
            if os.path.exists(p):
                for d in deps(p, set(known)):
                    if known[d] != m: visit(known[d])
        order.append(m)
    for m in sorted(mods):
        if m != main: visit(m)
    if main in mods: visit(main)
    for m in order:
        M = m[0].upper() + m[1:]
        name = m if m == main else "%s__%s" % (lib, M)
        opn = ["-open", Lib + "__"] if has_alias else []
        mli = os.path.join(srcdir, m + ".mli")
        if os.path.exists(mli):
            run(RV, "-c", *flags, *opn, "-o", os.path.join(OUT, name + ".cmi"), "-intf", mli)
        run(RV, "-c", *flags, *opn, "-o", os.path.join(OUT, name + ".cmo"), "-impl", os.path.join(srcdir, mods[m]))
        cmos.append(os.path.join(OUT, name + ".cmo"))
    run(RV, "-a", "-o", os.path.join(OUT, lib + ".cma"), *cmos)
    print("built", lib, len(cmos), "modules")

if __name__ == "__main__":
    which = sys.argv[2:]
    if "sexplib0" in which:
        build("sexplib0", LIB + "/sexplib0")
    if "shadow_stdlib" in which:
        build("shadow_stdlib", LIB + "/base/shadow_stdlib")
    if "internalhash" in which:
        build("base_internalhash_types", LIB + "/base/base_internalhash_types")
    if "intrinsics" in which:
        build("ocaml_intrinsics_kernel", LIB + "/ocaml_intrinsics_kernel", main="ocaml_intrinsics_kernel")
    if "base" in which:
        build("base", LIB + "/base")
    if "stdio" in which:
        build("stdio", LIB + "/stdio")
