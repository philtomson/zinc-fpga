# ZINC on FPGA

A CPU whose instruction set is OCaml bytecode, written in
[Hardcaml](https://github.com/janestreet/hardcaml) for the Digilent Nexys
A7-100T. It runs the unmodified OCaml 5.5.2 toplevel, with code and heap in
the board's DDR2.

The name comes from Xavier Leroy's 1990 report *The ZINC experiment: an
economical implementation of the ML language*, which introduced the abstract
machine that `ocamlrun` still implements.

The write-up is at
[tunbury.org](https://www.tunbury.org/2026/12/02/zinc-fpga/).

## How it fits together

- **The core** (`src/core.ml`) is a multi-cycle state machine implementing
  every instruction `ocamlc` emits, except the debugger's `EVENT` and `BREAK`. It
  includes closures and partial application, exceptions, effect handlers
  (fibers), objects, a copying garbage collector, and `caml_hash` and
  `caml_compare` in hardware. Values are 32-bit, as on 32-bit OCaml.
- **Lockstep checking** (`sim/`, `test/`): every test program runs in
  Cyclesim and is compared, instruction by instruction, with the trace from
  `ocamlrund` (`OCAMLRUNPARAM=t=2`). The reference is OCaml 5.5.2's runtime
  built for i686 (`tools/build-ocamlrund-i686.sh`), because the standard
  library depends on the word size.
- **The host** (`host/`, `bin/zinc.ml`) loads a bytecode executable into the
  board over a 2 Mbaud UART. It also runs, in OCaml, any C primitive the
  hardware doesn't implement: the core pauses, the host reads the arguments
  from the board's memory, writes the result and resumes the core.
- **Two board designs**: `board` keeps code and data in block RAM, and
  `zinc_ddr` puts them in DDR2 behind write-back caches. DDR2 uses
  [LiteDRAM](https://github.com/enjoy-digital/litedram). The generated core
  is in `ddr/build/gateware/`, and the host does the initialisation and read
  leveling (`host/ddr_init.ml`).

### What runs where

The toplevel itself runs on the FPGA: parsing, type checking, compiling a
phrase to bytecode and running it. `ocamlrun` also provides a library of C
primitives, though, and the board has no C library, so the host tool stands
in for the primitives the core doesn't implement.

| On the FPGA | In the host tool (`zinc`) |
|---|---|
| The OCaml compiler: parser, type checker, code generation | Terminal and file input and output |
| Running your compiled code | Floating-point arithmetic and number formatting |
| Function calls, pattern matching, integer arithmetic (including `Int32`, `Int64`, `Nativeint`) | The lexer's table-driven inner loop (splitting text into tokens) |
| Memory allocation and garbage collection | Reading compiled library interfaces (`.cmi` files) |
| Exceptions, effects, comparison, hashing | Other primitives not yet in the core |
| Common cases of array and string access, `Array.make`, byte bigarrays; reading and writing numbers in bigarrays (as `Cstruct` does) and in `Bytes`, byte swaps | Their other cases, and raising `Invalid_argument` |

The host tool doesn't understand what you type; it answers the core's
requests. Each request is at least one round trip over the serial line
(6 ms on the Tang board), so typed input spends most of its time waiting,
and float-heavy code is very slow.

## Building

Hardcaml v0.17 with OCaml 5.5.2. The scripts use
[day10](https://github.com/mtelvers/day10) to provide the opam dependencies.
Tests:

```
day10 exec --with-test . -- dune build @runtest
```

Bitstreams (Verilog from Hardcaml, then Vivado; the board is programmed from
the Raspberry Pi attached to it with openFPGALoader):

```
fpga/build.sh zinc_ddr          # or board, blinky, ddr_test
fpga/openxc7.sh board           # the open-source flow (Yosys + nextpnr)
```

openXC7 builds the block RAM designs, but DDR2 reads only work with Vivado's
bitstream.

## Running

The host tool runs on the Pi, next to the board's serial port:

```
tools/zinc-pi.sh build                     # build zinc on the Pi
tools/zinc-pi.sh run prog.byte             # load and run a bytecode executable
```

The OCaml toplevel, given a copy of the standard library's `.cmi` files on
the Pi:

```
OCAMLLIB=/path/to/stdlib tools/zinc-pi.sh run _build/ocaml-toplevel.byte
```

The scripts assume my setup: the ssh port and user for the Pi, the board's
serial device and the Vivado install path are set at the top of each script.

## The toplevel on a Sipeed Tang Console 138K

`tang_ddr` is the port to this board: the core at 12.5 MHz, code and heap
in DDR3 behind write-back caches, and the UART at 2 Mbaud. Everything runs
on the computer the board is plugged into. [Tang138K_port.md](Tang138K_port.md)
has the details of the port.

You need:

- an opam switch with OCaml 5.5.0 and Hardcaml v0.17,
- the Gowin IDE (`GOWIN_HOME`, default `~/tools/gowin`),
- the Gowin DDR3 and PLL IP, generated with the IDE. It can't be
  redistributed, so it isn't here: set `TANG_DDR_IP` to the directory
  holding `ddr3_memory_interface/` and `gowin_pll/`,
- `openFPGALoader` and `socat`, and permission to open the serial port
  (the `dialout` group on most Linux systems).

Run these from the top of the repository.

1. Build the host tool and the toplevel:

   ```
   eval $(opam env --switch 5.5.0 --set-switch)
   dune build bin/zinc.exe
   tools/build-toplevel.sh
   ```

2. Build the bitstream and load it into the board (about 15 minutes):

   ```
   fpga/gowin.sh tang_ddr
   ```

3. Run the toplevel:

   ```
   T=$PWD/fpga/build-gowin/toplevel
   env -u OCAMLTOP_INCLUDE_PATH -u OCAML_TOPLEVEL_PATH -u ZINC_SERIAL \
     OCAMLLIB=$T/ocaml \
     _build/default/bin/zinc.exe run $T/ocaml-toplevel.byte
   ```

`zinc.exe` is the terminal: the serial line carries its protocol, not text,
so `minicom` or `screen` won't work. It takes about 30 seconds to reach the
`#` prompt. End a phrase with `;;` and leave with `#quit;;` or Ctrl-D.
The `env -u` options stop an opam setup on your computer from pointing the
board's toplevel at your libraries. For line editing and history, put
`rlwrap` before the `zinc.exe` path.

Integers are 31 bits, as on 32-bit OCaml.

The bitstream is lost when the board loses power. To load it again without
rebuilding:

```
openFPGALoader -b tangmega138k fpga/build-gowin/tang_ddr/tang_ddr/impl/pnr/tang_ddr.fs
```

If the board doesn't answer after loading, unplug and replug the debugger's
USB-C cable and load it again. The serial port is assumed to be
`/dev/ttyUSB1`; for another, set
`ZINC_SERIAL="socat - /dev/ttyUSBn,raw,echo=0,ispeed=2000000,ospeed=2000000"`
and drop `-u ZINC_SERIAL` above.

## Your own programs on the Tang board

Any program compiled with `ocamlc` should run, within the limits below. Do
steps 1 (the host tool only) and 2 above first; the toplevel isn't needed.

Compile with OCaml 5.5.0, the switch the host tool was built with, listing
the files in dependency order:

```
eval $(opam env --switch 5.5.0 --set-switch)
ocamlc -o prog.byte mathx.ml main.ml
```

For a pure OCaml opam library, use
`ocamlfind ocamlc -package NAME -linkpkg`.

Then load and run it, giving the path to `zinc.exe`:

```
/path/to/zinc-fpga/_build/default/bin/zinc.exe run prog.byte
```

Only one program can use the serial port at a time, so close the toplevel
first. If `ZINC_SERIAL` is set, it overrides the default port.

- The program's input, output and files are your computer's.
- Its exit status is passed through. `zinc`'s own messages start with
  `[zinc]` and go to stderr.
- Integers are 31 bits.
- There are no command-line arguments: `Sys.argv` holds only the program
  name. Environment variables do reach the program.
- Libraries with their own C code won't work, probably including `Unix` and
  threads: neither the board nor `zinc` provides their functions.
- Floats, and many small reads or writes, are slow: each takes a round trip
  over the serial line.

## Conformance

`conformance/run.sh` runs single-file tests from OCaml 5.5.2's test suite on
the board and compares them with the 32-bit reference runtime;
`conformance/results.md` has the results.
