# MirageOS on ZINC

Can [MirageOS](https://mirage.io), a library operating system, run on the
ZINC machine on a Tang Console 138K?

Not as it stands. Some of its pure OCaml libraries should run, but a working
unikernel is a substantial project. The two fit well in principle: a
unikernel expects no operating system, and the board has none.

This is an assessment, not a design. Only what's under [Done](#done) has been
tested, and no MirageOS package has been installed or tried.

## What we have

| | |
|---|---|
| CPU | OCaml 5.5 bytecode, 32-bit values (31-bit integers), 12.5 MHz: roughly 2 million instructions a second |
| Memory | 64 MB of DDR3 in use behind write-back caches; about 31 MB for each of the collector's two semispaces |
| Link | One UART at 2 Mbaud, carrying the host tool's protocol |
| Devices | None besides the UART and memory: no network, disk or timer |
| Runtime | The core runs the instructions and some C primitives; `zinc.exe` on the attached computer runs the rest, at least 6 ms a call |

## Requirements

In order of how soon each is needed.

1. **Build a unikernel as bytecode.** The `mirage` tool produces native code
   for targets such as virtual machines and Unix. It has no target for
   bytecode on custom hardware. The first experiments can avoid the tool and
   link libraries by hand with `ocamlfind ocamlc`; a real port needs a ZINC
   target.
2. **Every C function replaced.** Each C primitive a library uses must be
   written in OCaml, built into the core, or provided by `zinc.exe` (which
   works, but is too slow for anything done often).
3. **Buffers as fast as memory.** MirageOS passes data as `Cstruct`s. Copying,
   and reading and writing the numbers in headers, have to run on the board.
4. **An event loop.** Lwt needs a way to wait for input or a timeout, and a
   clock. The core has no interrupts, so it would poll.
5. **Device drivers** in OCaml for the network, clock, random numbers and, if
   wanted, storage, against hardware the FPGA design provides.
6. **32-bit support** in every library used. Some may assume 64-bit integers.
7. **Booting without a computer**, for a unikernel that stands alone: the
   program loaded from flash, and no primitive left to `zinc.exe`.

## What's in the way

- **No build target.** See requirement 1.
- **C code.** `cstruct` is done (below). The cryptography libraries have far
  more C than it does, and are likely the largest job here.
- **Floating-point operations go to the host**, at least one call each.
- **No network interface.** Frames go over the serial line (step 4). The
  board has no Ethernet port. It does have a
  second USB-C port, labelled `FPGA`, wired to the FPGA's pins: nothing
  appears on the computer unless the design contains a USB device core. Any
  device also needs a way for OCaml code to reach it, which the core lacks.
- **No time or events.** The only clock a program can read comes from
  `zinc.exe`.
- **Speed.** 12.5 MHz is enough for experiments, not for a busy network
  service. A faster clock needs changes to the core (see `STATUS.md`: 25 MHz
  needs the data-cache path shortened, 50 MHz needs pipelining).
- **Chip timing.** Every addition to the core has to be rebuilt and checked.
  One addition upset the DDR3 controller's timing, which was then fixed.

## Implementation order

Each step is meant to show what the next one will cost.

### 1. Lwt, with the serial line as input and output

Run a small protocol or state machine on Lwt. It should work today.

*Partly done:* two tasks using Lwt's core alone interleaved correctly on the
board. Lwt waiting on input or a timer hasn't been tried.

### 2. Cstruct

*Done.* See below.

### 3. Numbers in buffers

Done: see below.

### 4. A network stack over a pretend network

Install the MirageOS network libraries and run them against a network carried
over the serial line, with the computer at the other end. This needs no new
hardware, and shows which C functions, 64-bit assumptions and missing
primitives remain, and how fast it runs.

Finished when the board answers a ping, then a small TCP or HTTP request.
Done: see below.

### 5. A network interface on the second USB port

Add a USB device core on the `FPGA` port, with a driver in OCaml. As a
network-class device (CDC-ECM or NCM) it would show up on the computer as an
Ethernet adapter, so no extra hardware is needed; a USB serial device
carrying IP is the simpler fallback. Add a hardware timer and a random number
source with it.

Not yet checked: how the port's data lines are wired (straight to the FPGA or
through a PHY chip), which open-source USB core fits, and its clock needs.
Worth doing only if step 4 is encouraging.

### 6. A ZINC target and standing alone

The aim is a self-contained board, with `zinc.exe`'s work done by the AE350 on
the chip (see the README). That needs room in the core's logic first.

Teach the `mirage` tool a ZINC target. Load the unikernel from flash, and move
or replace every primitive still served by `zinc.exe`.

## Done

**Cstruct (step 2).** Its seven C functions are provided, with the multi-byte
bigarray accessors and byte swaps (in `zinc.exe`). The core does the three
copies and the fill on plain bigarrays; views of them, comparison and the
alignment check are host calls.

| Copying 1,500 bytes | |
|---|---|
| Through `zinc.exe` | about 78 ms |
| In the core | about 0.4 ms |

`test/cstruct/cstruct_test.ml` gives the same output on the board as under
native `ocamlrun`. It isn't built by `dune`, so that the project doesn't
depend on `cstruct`.

**Numbers in buffers (step 3).** The core does 2, 4 and 8-byte reads and
writes on plain bigarrays, single-byte reads and writes, and the byte swaps.
Views, `int8` reads and out-of-range indexes are host calls.

`test/cstruct/header_test.ml` builds and parses IPv4 and UDP headers. It made
about 70 host calls a packet and now makes none in its loop: 20,000 packets
take about 13 s on the board, under 0.7 ms each.

**Ping and HTTP over the serial line (step 4).** MirageOS's Ethernet, ARP,
IPv4, ICMP and TCP libraries, unchanged, answer `ping` and serve a page on
the board. `test/net/stack.ml` is the program, with ZINC versions of
`Mirage_net.S`, `mirage-sleep` and `mirage-mtime`. Frames travel as host calls
to `zinc.exe`, over UDP on the computer, and `socat` joins that to a TAP
device. The page is hand-written HTTP, not `cohttp`.

Build in a switch with `ethernet`, `arp` and `tcpip`, then ping or fetch (no
root needed; `sim` or `native` instead of `board` also work). `board` uses
`zinc.exe` and the loaded bitstream as they are, so rebuild them in the main
project's switch after changing the host or the core:

    dune build --root test/net
    test/net/ping.sh board test/net/_build/default/stack.bc
    test/net/ping.sh board test/net/_build/default/stack.bc curl http://10.0.0.2/

| On the board | |
|---|---|
| Startup to listening | about 10 s |
| Ping round trip | about 73 ms |
| Page request | about 0.57 s (the first about 0.64 s), with requests 2 s apart |

Reading the clock costs no host call: `zinc.exe` leaves the time in the last
four bytes of each receive buffer (`Zinc_net.now_ms`), which took a request
from 1.11 s to 1.01 s and steadied the ping. The faster DDR3 bridge and the
three calls moved into the core then took a request to 0.57 s and the ping to
73 ms (measured on the 32 KB-cache build, with and without the AE350).

Two things were needed for TCP:

- **`Bytes` numbers in the core.** The random generator TCP uses (HMAC-DRBG
  over SHA-256) reads and writes `Bytes` 32 and 64 bits at a time. Each was a
  host call: in the simulator, 16,482 at startup and 5,574 per request, and
  245 and 89 with the accesses in the core.
- **Dropping repeated SYNs.** The board can take over a second to answer, so
  the computer sends its SYN again. `tcpip` 9.0.1 then opens a second
  half-open connection in place of the first, and the request is never read.
  Every second request failed. `stack.ml` drops the repeat.

Still to do before using it for anything real: `zinc.exe` computes the
checksum and supplies the generator's seed, and `mirage-crypto`'s ciphers are
not provided.
