# The AE350 beside the ZINC machine

The GW5AST-138 has a hard RISC-V, the AE350 (an Andes A25, RV32). The aim is
for it to do what `zinc.exe` does on the computer, so that the board runs on
its own. It now shares the DDR3 with the OCaml machine, talks to it over a
byte link, loads programs onto it and answers their host calls, all from OCaml
bytecode running on the AE350. The OCaml toplevel runs this way, with no
computer attached except a serial terminal.

    fpga/gowin.sh tang_ddr_ae350

## What is where

| | |
|---|---|
| `alive.c`, `crt0.S`, `link.ld`, `build_rom.sh` | The boot ROM (1,024 words). At power-up it boots the SD card (below). It answers `AE350?`, and `LOAD!` plus a length and the bytes puts a program in the DDR3 at address 0 and runs it. `LINK?` tests the machine link. |
| `ae350_side.v`, `ae350_axil.v`, `ae350_ddr3_ahb.v`, `ddr3_share.v` | The AE350's bus and its port to the DDR3, which it shares with the machine's DDR3 bridge. The machine's addresses are used as they are (its code and data are in the first 68 MiB); the AE350's are a 128 MiB window at 256 MiB, so the two never touch. The machine has priority. |
| `ae350_link.v` | The byte link between the AE350 and the machine's serial protocol, at 2 Mbaud, with a 16-byte receive FIFO (64 bytes did not route). |
| `rt/` | Running OCaml 5.5.0 bytecode on the AE350: the runtime for RV32 with newlib (`build-runtime.sh`), a 32-bit `ocamlc` (`build-ocamlc32.sh`), Base, Sexplib0 and Stdio for it (`build-libs32.sh`), the DDR3 startup and platform code, `build-image.sh`, and `load.py`. |
| `host32/` | The host's work in OCaml with 32-bit words: see below. |
| `sim/` | Verilator tests of the link and the top level. |

The memory map seen by the AE350's program:

- Data memory 0 to 0x7FFF_FFFF is the DDR3, through the arbiter.
- The boot ROM is at 0x8000_0000.
- The link is at 0xE800_2000: `+0` is data (a write sends a byte; a read has bit 8 set
  when a byte is valid), `+4` is control (bit 0 sending, bit 1 a byte waiting, bit 2
  overrun, bit 8 link selected; a write to bit 0 selects the link).
- UART1 (the console, 115200 8N1) is at 0xF020_0000.

While the link is selected the serial pin no longer reaches the machine, so a
program that dies without selecting it back (`select 0`) leaves the computer
unable to ping the machine until the bitstream is reloaded.

## Booting from the SD card

The AE350's own SPI controller (SPI2) is wired to the microSD slot, at 12.5 MHz (25 MHz fails
on this board). Make a card from a program image and write it, which destroys what is on it:

    fpga/ae350/host32/build-zinc.sh zinc32.bin CMI_DIR PROG.byte...
    fpga/ae350/rt/make_sd_image.py zinc32.bin zinc32.img
    sudo dd if=zinc32.img of=/dev/sdX bs=1M conv=fsync      # check the device with lsblk

At power-up the boot ROM waits two seconds, in which Ctrl-C on the serial port stops it, then
loads the card (5.65 MB in about 4 s), checks the checksum and runs the program. With no card
or a bad one it takes the commands below, as it does after the program exits. `load.py` needs
those commands, so with a card in, `quit` the program first.
(With no card this has been checked on the board; a card without an image has not.) The same loader can be sent over
serial (`rt/build-sdboot.sh`). The card code is `sdboot.h`.

## Alive check

To ask it whether it is alive, with nothing else using the serial port:

    fpga/ae350/ask.sh

It sends `AE350?` at 115200 baud (`zinc.exe` uses 2,000,000) and the AE350
answers with a line like `AE350 alive, misa 4094312d count 00000007`. The
count goes out to the FPGA's logic and back.

## Running OCaml on it

Needs the xPack `riscv-none-elf-gcc` (`XPACK`), OCaml 5.5.0's source at
`~/opt/src/ocaml-5.5.0` and the opam 5.5.0 switch. Once:

    fpga/ae350/rt/build-runtime.sh        # libcamlrun.a and shims, into ~/opt/ae350-runtime
    fpga/ae350/rt/build-ocamlc32.sh       # ocamlc-rv32, which needs tools/i686/ocamlrun

Then a bytecode program becomes an image and goes to the board:

    fpga/ae350/rt/build-image.sh PROG.byte OUT.bin
    fpga/ae350/rt/load.py OUT.bin         # ~33 s per 380 KB at 115200 baud

`ocamlc` takes its word size from the `ocamlrun` it runs on, so programs for the AE350 are
compiled with `ocamlc-rv32`, which runs under a 32-bit `ocamlrun`. Three things the board
needed that are easy to get wrong:

- **Leaving a program:** write back the D-cache (`csrw 0x7cc,6`), then `fence.i`, then turn the
  caches off (`csrci 0x7ca,3`), in that order. Otherwise the next program loaded runs stale
  instructions and hangs.
- **Atomics:** `amoswap.w` on a DDR3 line that is not already in the cache repeats its bus
  read forever, so the runtime is built without the A extension and `atomic_shim.c` supplies
  the atomics.
- **The serial bridge:** never set a non-standard baud on the bridge to the board
  (`/dev/ttyUSB1`); it wedged twice.

## The host calls, in OCaml (`host32/`)

`zinc.exe` loads a program onto the machine and answers its host calls (the primitives the
core doesn't implement). `host32/` does the same on the AE350, over the link:

- `link.ml`, `link_io.ml`: the machine's protocol. Reads fetch a few words (many when
  scanning); writes are queued and sent as bulk runs.
- `calls.ml`: the primitives, with words as `int32` (an `int` is 31 bits on the AE350, so the
  top bit would be lost). It covers strings, bytes, arrays, floats, boxed integers,
  comparison, `Printf`'s formatting, bigarrays, the parser and lexer
  engines, effects, console input, files and what the toplevel needs (marshalling, the symbol
  tables, loading compiled phrases).
- `runner.ml`: the loop that waits for the machine to stop and answers.
- `loader.ml`, `zinc32.ml`: the image builder and a `zinc>` prompt (below).
- `pc/`: the same code built for the computer over the serial port (`dune build
  fpga/ae350/host32/pc/main.exe`; `HOST32_TRACE=1` traces the calls). It is much faster to
  iterate with, and every change should pass it first.

Test against `tools/i686/ocamlrun`, the 32-bit reference: output that depends on the integer
size (`boxed_test`, `hash_test`) differs on a 63-bit `ocamlrun`. Of the 31 test programs,
all 31 match through the PC build and most have also been run on the board, `rec_test`
included (its loop is 2,000 iterations, one host call each; at 60,000 it took about 14 minutes
on the PC build and over 25 on the board). `host32/build.sh PROG.byte OUT.bin` makes a
board image for one program.

### The toplevel on the AE350

    fpga/ae350/host32/build-toplevel.sh TOPLEVEL.byte CMI_DIR OUT.bin
    fpga/ae350/rt/load.py OUT.bin

`OUT.bin` (5.7 MB; the ROM loader takes about 8 minutes) holds the host code and a blob in
DDR3: the machine's load packets for the toplevel, its symbol sections and the top-level
`.cmi` files, served read-only at `/usr/local/lib/ocaml`. After it starts, the console is the
toplevel's: type OCaml at the `# ` prompt.

To type at it yourself, from a terminal:

    INTERACTIVE=1 fpga/ae350/rt/load.py OUT.bin

Each line you enter is sent to the board when its prompt (`zinc> ` or `# `, or `SEND_AFTER`, a
regular expression) is at the end of the output, so typing ahead is safe (the console's
receive FIFO is only 16 bytes, so typing ahead of a busy program loses bytes if sent at
once). A line with only `^D` is sent as end-of-file (0x04), which leaves the toplevel and
returns to `zinc>`, where you can `run` another program. The session ends when an `[exit NN]`
is followed by a second of silence (the final `quit`; `zinc>` prints an `[exit NN]` after each
program and its prompt soon after), at end of input, or on Ctrl-C. Your terminal shows
what you type, so the board's echo of each line is hidden. To attach to a board that is
already waiting at its prompt, without loading again, give `-` for the image:

    INTERACTIVE=1 fpga/ae350/rt/load.py -

(the first prompt is assumed, so nothing shows until you type). The ROM loader's 8 minutes are
spent once per bitstream load; leaving `load.py` with Ctrl-C leaves the program running.

For scripts, `SEND='1+1;;\n' SEND_AFTER='# ' load.py OUT.bin` types its lines the same way, one
per prompt, and ends at `[exit NN]` or after `QUIET` seconds with no output (default 3).

Timing on the board, measured: about a minute from `run ocaml-toplevel` at the `zinc>` prompt
to the `# ` prompt, which is mostly sending the 3.8 MB executable's code and data over the
machine link (2 Mbaud, inside the fabric); then a phrase takes seconds.

Files: the bundle is read-only and in DDR3. Over it is a writable in-memory file system, so
`open_out`, `#use` of a file just written, rename and remove work; files last until the
program exits. There is no SD card, flash or network driver yet. `Marshal.to_channel` is not
done.

### zinc.exe on the AE350

    fpga/ae350/host32/build-zinc.sh OUT.bin CMI_DIR PROG.byte...

makes an image whose prompt `zinc>` loads bytecode executables from `/bin` (the ones given)
or any path, onto the machine, and answers their host calls: `run NAME`, `ls [DIR]`, `help`,
`quit`. It is interactive in the same way: `INTERACTIVE=1 load.py OUT.bin`. `ls` lists what
was bundled; a program is added only by rebuilding the image. `loader.ml` is `zinc image` and `zinc run` for the AE350: it reads the executable's
sections, renumbers the C calls the core implements (`prim_ids.ml`, generated from
`isa/primitive.ml`), writes the code and the global data (unmarshalled directly into the
machine's memory) and sets the registers.

## Speed

Host calls are served by OCaml bytecode on the AE350, so what the runtime and the memory system
cost decide how fast they are. Measured on the board:

- A store to a new 32-byte cache line costs about 1,100 cycles (a DDR3 line fill); a `fence`
  after a dirty line about 1,000 more; a working set of 16 KB or less runs at 8 to 10 cycles a
  word, one of 64 KB or more at about 142.
- So `build-runtime.sh` compiles the runtime's C through assembly with the `fence`
  instructions deleted (one core, nothing to order), and `platform.c`'s default
  `OCAMLRUNPARAM` is `d=1,s=2k`, a 16 KB minor heap that stays in the data cache
  (`-DRUNPARAM=` overrides it). List building went about 7 times faster with no fences,
  and boxed `Int32` code 2.7 times faster with the small heap; an empty minor collection
  fell from 367,000 to 17,000 cycles.
- `build-runtime.sh` runs `git clean` in the OCaml source, which deletes the cross compiler and
  `runtime/prims.c`: run `build-ocamlc32.sh` (with `R32=tools/i686/ocamlrun`) and `make
  runtime/prims.c` in the source afterwards.
- A host call costs from about 10,000 ticks (a flush) to over a million (the parser and
  lexer engines, formatting). `host32` keeps the parser and lexer tables between calls
  (`Calls.Const`, emptied when the core's collection count changes), formats a plain `%d`
  directly, writes each unmarshalled field once, queues pending writes in an int array and
  raw bytes (a list of boxed words was promoted out of the minor heap by every collection,
  about half of the host's time), and uses `Array.unsafe_get` in the link's hot loops, because in
  bytecode a bounds-checked array access and `Bytes.blit` are each a call into C. Together
  these cut the toplevel session's host primitive time from 3,527M ticks to 1,844M.
- What is left is mostly `Int32` boxing (about 600 cycles a C call) and the interpreter itself;
  the next step would be C stubs for `peek`/`poke` and the unmarshaller's inner loop.
- To find out where time goes, link an instrumented runtime (`-finstrument-functions` hooks that
  keep a shadow stack and sum `mcycle` per function, dumped over the UART at exit) with
  `PROF_OBJ=hooks.o build-zinc.sh ...`; `HOST32_TRACE=1` on the PC build prints each call and the
  link packets sent so far. Batching the reply packets and prefetching stack words made it
  slower and were dropped.

## Things that were necessary for the hardware

- The AE350's PLL at site `PLL_R[0]` (`ae350.cst`); from any other it never
  leaves reset.
- Holding its reset for about 170 ms after the PLL locks, or a reload leaves
  the old program running from its caches.
- A 50 MHz bus. At 100 MHz the path through the AE350's `HREADY` missed timing.
- Silence on the serial pin until asked. The two transmitters are ANDed, and
  the AE350 printing unasked made `zinc.exe`'s first ping fail.

Routing is marginal: place option 0 (the default) routes, 1 to 3 didn't. The
loaded bitstream's ROM predates `alive.c`'s `LINK?` retry; a new ROM needs a new route.
