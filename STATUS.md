# STATUS — ZINC port to Tang Retro Console 138K

Last updated: 2026-12-13 (toplevel running)

## Update 2026-12-13: the OCaml toplevel runs on the board

Supersedes the older notes below where they disagree.

- **Toplevel wild jump: bad interface files, not the FPGA.** The
  hand-written `.cmi` converter produced files that also crash a plain
  native `ocamlrun`. `tools/uncompress_cmi.ml` rewrites them with the
  compiler's own decompressor; `tools/build-toplevel.sh` builds the
  toplevel and its library. On the board: 1,028,777 words loaded,
  definitions, `List.map` and `Printf` work, exit 0.
- **DDR bridge timing.** The wait states compared 256 bits straight from
  the IP's read outputs (46-49 MHz achieved on a 100 MHz clock, every
  build since E3). The read data and valid are now registered and the
  compare pipelined: 95.7 MHz, worst miss 0.45 ns. `rd_data_r` is
  loaded only while `rd_data_valid` is high; `test/test_bridge.ml`
  drives junk on the bus at other times.
- **Caches** are back to 16K words each (32K was tried for the toplevel
  crash, which was unrelated).
- **Core clock** 12.5 MHz.
- **UART at 2 Mbaud** (was 500 kbaud): `src/uart.ml` takes a fraction,
  here 25 cycles per 4 bits; `test/test_uart.ml` covers it. That build
  meets timing on every clock (controller 100.2 MHz, core 14.4 MHz). All
  27 programs pass on the board; the toplevel session takes 63 s (142 s
  at 500 kbaud): about 20 s loading, much of the rest host-call round
  trips.
- **socat 1.8.1 sets the wrong speed for `bNNNN` options** (`b2000000`
  gave 3500000). Use `ispeed=`/`ospeed=`, now the host tool's default.

### Primitives moved into the core

`caml_atomic_load_field`, `caml_ba_dim_1`, `caml_ba_set_1` (byte
elements, C layout) and `caml_array_make` now run on the board; other
cases are still host calls. `test/programs/prim_test.ml` covers both
(matches native `ocamlrun`; not yet in the lockstep tests). The toplevel
session went from 1,434 host calls and 44.8 s to 729 and 37.5 s; single
inputs take 0.7 to 4.5 s (before: 1.2 to 6.2 s).

The first build missed 100 MHz on the DDR3 controller (73.7 MHz, state
decode to the IP's `app_en`). `Ddr3_bridge` now keeps that decode in
two registers; 104 MHz. Writing `latency_timer` on the host doesn't
change the 6 ms round trip.

### HTTP over the serial line, and Bytes numbers in the core

TCP on the board first never got to "listening": HMAC-DRBG made 16,000 host
calls for `Bytes` get/set. The core now does them (`Num_trim` and the
`num_object` flag reuse the bigstring states): controller 100.8 MHz, core
16.1 MHz. Then every second request hung: a retransmitted SYN makes tcpip
9.0.1 replace the pending connection with a new ISN. `stack.ml` drops repeats.
Debug with tcpdump inside ping.sh's namespace (`-Z root`).

### Ping over the serial line (MirageOS step 4)

`test/net` answers ping with the MirageOS libraries (see MirageOSPlan.md).
`zinc.exe` gained the frame calls (`ZINC_NET`, host/net_udp.ml), tcpip's
checksum and mirage-crypto's start-up calls. First board runs never got to
"listening": each `Bytes.set_int64` read and rewrote its whole buffer over
serial (16 KB, 0.48 s a call, 2,048 times). The accessors now touch only the
words involved. The simulator hid it, since its memory accesses are cheap.

Recovery: after `zinc.exe` is killed mid-run, the next connection says the
board didn't answer and the one after works.

### Numbers in buffers, and the DDR3 handshake timing

The core does the 2/4/8-byte bigarray accesses and the byte swaps. The first
build missed the controller's 100 MHz (98.6): the placer had put the two LUTs
that make `cmd_en` and `wr_data_en` 70 rows from the IP. Place options 1 and 2
failed to route and route option 1 ran past 90 minutes. Pinning the shared
LUTs was worse (93.9), since they also feed the bridge's state machine. Now
the top level has its own two LUTs, pinned beside the IP
(`fpga/tang_ddr_top.v`, `tang_ddr.cst`): controller 102.2 MHz, core 15.2 MHz.
All tests and the toplevel pass on the board.

### Fewer calls from the toplevel

`tools/toplevel_main.ml` reads input a line at a time and prints each
result in one write. A repeated `let x = 1 + 2;;` went from 74 host calls
and 1.0 s to 52 and 0.7 s. A call costs about 14 ms (one round trip to
learn the core stopped, usually one or more to serve it). The first
definition of a session also pays 0.9 s in `caml_realloc_global`.

### Cstruct (towards MirageOS)

`cstruct`'s seven C functions and the `caml_ba_uint8_get/set16/32/64` and
boxed `bswap` primitives are now provided. The core does the three blits
and the fill on plain bigarrays (about 3 cycles a byte: 1,500 bytes in
0.4 ms, 78 ms through the host); views, compare and the alignment check
are host calls. Test: `test/cstruct/cstruct_test.ml` (matches native;
not built by dune, to avoid the dependency). Meets timing (controller
104 MHz, core 15.4 MHz).

Next obstacle: `Cstruct.BE/LE.get_uint16` and friends are one or two
host calls each, which is what parsing packet headers does.

### Host-call round trips

A round trip to the board takes 6 ms whatever its size (up to 384 bytes
of reply), so host calls are timed by how many they make. Two changes
took the toplevel session from 63 s to 44.8 s:

- `cached_memory` reads aligned 64-word blocks (`caml_obj_dup` and
  `caml_ba_set_1` walk downwards, so blocks starting at the wanted word
  missed every time).
- The lexer's tables are kept between calls, until a garbage collection
  (`Engines.Lexer_tables`): `caml_new_lex_engine` 9.0 s to 1.5 s.

Not done: 1,434 calls still cost at least a round trip each (`ba_set_1`,
`ba_dim_1`, `atomic_load_field` could run on the board), and loading the
image is about 20 s. A single 16 KB read lost 1.5 KB; 8 KB was complete.

### Core clock: what stops 25 MHz (experiment builds, not committed)

| Build | Core target | Core Fmax | DDR controller |
|---|---|---|---|
| shipping | 12.5 MHz | 14.4 MHz | 100.2 MHz |
| same caches | 25 MHz | 17.0 MHz | 87.4 MHz |
| 9-bit data cache | 25 MHz | 21.1 MHz | 90.4 MHz |

With the shipping caches the worst paths are one cycle: data cache out,
decode, add, choose `data_raddr`, back into the data cache (59 ns at
the 25 MHz target, mostly routing). The smaller data cache still leaves
47 ns paths, many starting at core registers, and costs 23% more cycles
on the toplevel session (simulated, 25 MHz memory latency; 1% on
gcstress and overflow_test). So 25 MHz needs changes to the core, and
50 MHz needs it pipelined. The 50 MHz build failed in place-and-route.
- **Verilator simulation** of the core and caches: `tools/vsim/run.sh`.
  It runs the toplevel to completion in about 20 s and stops at the
  first instruction outside the code.
Plan: `Tang138K_port.md` (phases 0–4). This file is the lab notebook:
what was tried, what happened, current theories, and open threads.
It is not a roadmap — `Tang138K_port.md` is.

## TL;DR

- A **working DDR3 ZINC build runs on the Tang Console 138K**: hello
  world and 17 of the 18 test programs in `test/programs/` produce
  correct results, including `effects_test` (47,087 instructions) and
  `gcstress` (4.23M instructions).
- **`calc_test` diverged on hardware/simulated-board** (`1 + 2` → `0`,
  `-4 / 2` → Division_by_zero) while passing in Machine-level sim
  and natively. **Root cause found and fixed in host code**:
  `Protocol.cached_memory` chunk fills overwrote unflushed host
  writes with stale board values (`host/protocol.ml`; see item 12
  below). Board sim now computes correctly. The earlier
  `Await`-peek theory from `RECOMMENDATONS.md` was tested and
  refuted (await words match fresh peeks at the correct base on
  all 76 calls; flush writes verify clean).
- **Separate hardware load-corruption issue**: sustained loads
  corrupt data words (15–69 mismatches in raw-protocol load tests,
  consistent on re-peek) and hardware calc runs diverge at wild
  pcs. **Root cause identified as a one-response slip in
  `src/ddr3_bridge.ml`** (theory from updated `RECOMMENDATONS.md`,
  confirmed by existing mismatch data + a live hardware test +
  bridge-only sim): after a read timeout re-issue, the late first
  response is accepted for the retry, leaving a spare response
  that the *next* read takes for its own answer — every following
  read returns the previous line. Fixed in the bridge (drain
  window before re-issue; after a re-issued read completes, a
  Flush state discards late spare responses until quiet for
  1024 cycles — an earlier spare-flag version was killed after
  review found it would make every later read slow; bridge-only
  sim with a queued fake IP passes late-in-drain, late-after-
  reissue and lost cases with normal later-read latency). E5
  bitstream with the Flush fix **verified on hardware**: slip
  test clean, calc load-integrity 0 mismatches, full suite passes.
  Smaller loads (hello, `one` image) verified clean earlier.
- **OCaml toplevel on Tang: not yet working.** A toplevel built
  from the installed 5.5.0 compiler-libs loads and starts up
  (hundreds of host calls, `.cmi` reading works after converting
  the stdlib copies from compressed to standard marshal format),
  then diverges to a wild pc beyond the code on both hardware
  (E5, pc 825428 after 248 host calls, deterministic) and in
  Machine-level sim (after 738 host calls, then sledding through
  zero-filled code). Bisect in progress via a fully-logging sim
  rerun; F4-bitstream hardware session also in progress. See
  "OCaml toplevel on Tang" below.
- The board currently has the E5 bitstream flashed (Flush bridge
  fix) and the core halted cleanly after `gcstress` (PMOD `d0`).
  See "Current board state". (F4 bitstream was flashed later for
  the toplevel session — see that section.)
- Getting builds routed on the GW5AST-138C was the long pole: the
  vendor router needs ~10–50 min per attempt and fails often
  (placement lottery); the open flow times out in routing and cannot
  read the encrypted Gowin DDR3 IP at all.

## Environment facts (verified on this machine/board)

- Board: Sipeed Tang Retro Console 138K, `GW5AST-LV138PG484AC1/I0`
  device C, idcode `0x1081b`, 1 GiB DDR3 (x32), PCB 32001C.
- The "FT2232" (`0403:6010`, "USB Debugger", `/dev/ttyUSB1`) is a
  **BL616 MCU emulating an FTDI**, Sipeed partner firmware serial
  `2025041420` (latest for Console). JTAG (ch A) + UART (ch B).
  Dual-mode: PC-bridge if USB host detected at boot, else TangCore
  standalone (not our mode; JTAG works, UART forwards).
- **UART wedge**: after many flashes the FPGA→host direction goes
  silent (host→FPGA keeps working — proven with a diagnostic design
  whose PMOD display counted received bytes: 10/10 received while
  host saw nothing). **Fix: unplug/replug the MCU USB-C cable
  (power-cycles the board, wiping SRAM), then immediately reflash.**
  Sometimes needs 2 cycles. JTAG reflash alone also recovers a
  wedged *design* (but not a wedged bridge).
- PMOD-DTx2 module is in **PMOD0** (not PMOD1). Balls (LiteX
  `TangConsoleDock` + Sipeed schematic `PMOD0_IO0..7`, verified on
  hardware): A=E18 B=F18 C=C22 D=G22 E=G21 F=V18 G=V19 Sel=B22,
  LVCMOS33. (PMOD1 would be A=D22 B=E22 C=E21 D=F20 E=F19 F=W19
  G=W20 Sel=D21.)
- Toolchains present:
  - Gowin IDE V1.9.12.03 at `/home/phil/tools/gowin/` (`gw_sh`
    needs `LD_PRELOAD=/lib64/libfreetype.so.6 QT_QPA_PLATFORM=minimal
    LD_LIBRARY_PATH=$GOWIN_HOME/IDE/lib`, only for that process).
  - oss-cad-suite at `~/bin/oss-cad-suite` (yosys 0.71+164,
    nextpnr-himbaechel, gowin_pack, openFPGALoader).
  - opam switches: `hardcaml` (OCaml 5.2.1 + Hardcaml v0.17.0) and
    `5.5.0` (OCaml 5.5.0 + Hardcaml v0.17.1). **Use the 5.5.0 switch**
    for host tool + test programs (close to the author's 5.5.2).
    The repo scripts' `day10` is not installed on this machine
    (source at `~/devel/OCaml/day10`, binary not built);
    `fpga/gowin.sh` falls back to `opam env --switch 5.5.0` —
    consider switching it to 5.5.0.
  - No 32-bit multilib (`gcc -m32` fails: no crt1.o), so
    `tools/build-ocamlrund-i686.sh` cannot run here and
    `dune build @runtest` (lockstep tests) is **not runnable** on
    this machine. Hardware runs + Cyclesim drivers are the
    substitute verification path.
- Baud rates through the BL616 bridge measured accurate
  (500k → 501,357; 1M → 1,001,774; 2M → 2,002,561; 115200 → 115,610).

## Phase 0 results (completed)

1. **UART bidirectional** at 115200 and 2 Mbaud, and later 500 kbaud,
   after the replug-then-flash recipe. Minimal Verilog echo/banner
   spikes in `/tmp/opencode/zinc-tang/` (`uart_spike{,2}.v`).
2. **RAM inference**: Hardcaml-pattern RAMs (96K×32 code + 32K×32
   data) infer cleanly to **256 SDPB** on GW5A-138C (limit 340) via
   both vendor synthesis and yosys `synth_gowin`. No SDP32-doubling
   blow-up observed with IDE 1.9.12.03.
3. **PMOD0 pinout** verified on hardware (counter display test).
4. Key (F4): places at LVCMOS15; function/polarity untested.
   Designs use a POR counter instead and don't bring the key out.

## Builds attempted

### Vendor flow (gw_sh, GW5AST-LV138PG484AC1/I0 dev C)

Synthesis is fast (~2 min). Placement ~1 min. **Routing Phase 1 is
the long silent phase** (7–47 min CPU) and often ends in
`ERROR (PR0004): N unrouted nets`. Outcome is highly
placement-luck-dependent (deterministic per netlist+options+source
order — cf. BitNet's notes on source-order sensitivity).

| # | Design | Config | Result |
|---|---|---|---|
| V1 | tang_bram (256 BSRAM) | default opts | Routing Phase 0 >25 min, killed by user instruction timeout mishap (see below) |
| V2 | tang_bram | place2/route0, 2 h timeout | Still in routing at ~55 min when user chose to kill it for DDR path |
| V3 | tang_ddr 32K caches, fabric ÷4 core clock | place2/route0 | **Failed routing: 1,705 unrouted nets** (LUT 38,751+ALU 5,586, BSRAM 172, DSP 32) |
| V4 | tang_ddr 32K caches, **direct 50 MHz core** | default opts | **Failed routing: 845 unrouted**; routing phase 1 took 47 min |
| S1–S4 sweep | tang_ddr 32K (S1,S2) / 16K (S3,S4) caches, canonical SRC order (wrapper,sdc,top,IP…,cst) | place/route opt combos | **S3 routed** (16K caches, place0/route0). S1: 508 unrouted. S2: 2,699. S4: 17,066 |
| S3 | = s3 above, direct 50 MHz core | timing: sys_clk **14.124 MHz achieved** vs 50 constraint (TNS −84.45k, 6,430 endpoints); controller_clock 79.4 MHz (−5.58, 5 ep) | DDR primer passed (PMOD `00`), ping worked, but **wedged under load** (`b1`, no replies) — 50 MHz core paths don't close |
| D1 | s3 params + fabric ÷4 (12.5 MHz core, 500 kbaud) | routed | core Fmax ~15.9 MHz; controller −20.5 TNS. Primer passed, hello **wedged at post-load ping**. No read-retry in bridge yet |
| D2 | s3 params + hard CLKDIV ÷4 | routed | core clock **clean** (18.1 MHz achieved ≥12.5, 0 failing); controller −11.08/5ep. **Primer never passes** (PMOD C0 forever, host falls back to Nexys `Ddr_init` and fails there) |
| E1 | CLKDIV ÷4 + **read timeout/retry** in bridge | place0/route0 canonical | Routed. Core 17.53 MHz ✓ clean; controller −15.08/31ep. **Hello + 17/18 tests pass** (below). calc wrong |
| E2 | CLKDIV ÷4 + read-retry, place1, original SRC order | routed | Core 17.42 ✓; controller −11.02/4ep. `one` execution **hangs forever** (core running, host timeout) |
| E3 | E1 + **write-verify-retry** in bridge | place0/route0 canonical | Routed. Core 16.25 MHz ✓; controller −36.67/27ep, 49.4 MHz achieved. **calc still wrong** (same deterministic result as E1) |

Notes:

- In all routed builds, the failing `controller_clock` endpoints are
  **inside the vendor DDR IP** (`u_eye_calib_rmove`, `wr_fifo` SDPB
  clocks, PHY `in_fifo` — clock-network insertion/pulse-width paths),
  present even in functioning placements (s3, E1). They correlate
  with intermittent DDR misbehaviour under sustained traffic but are
  not obviously the (only) cause of failures.
- The 2 h `timeout` in `fpga/gowin.sh` was raised from 30 min after
  the first build was killed by it; a `kill -9` of the `timeout`
  wrapper once also killed the orphaned `gw_sh` (process-group
  cleanup) — don't repeat that; kill the whole group or nothing.
- E3 bitstream: `/tmp/opencode/zinc-tang/tangddrE3/tangddrE3/impl/pnr/tangddrE3.fs`
  (also E1/E2/D1/D2/S3 .fs in sibling dirs).

### Open flow (yosys + nextpnr-himbaechel + gowin_pack)

| # | Design | Result |
|---|---|---|
| O1 | tang_bram, `synth_gowin` (DSP on) | Synth OK (58 s, 816 MB). 5× `MULT36X36` cells emitted by ABC's DSP pass; **nextpnr placement fails**: "no BELs remaining for MULT36X36" |
| O2 | tang_bram, `synth_gowin -nodsp` | Synth OK: DPB 256, LUTs ~29.6k (incl. ALU 8,229 from LUT multipliers), no MULT cells. **nextpnr routing timed out at 40 min** (~600 overlaps left, placement Fmax est. 22.18 MHz → core would need ≤12.5 MHz; we built that variant, same timeout) |
| O3 | tang_ddr (real vendor IP) | **Blocked at synthesis**: `ddr3_memory_interface.v` is encrypted (`` `pragma protect ``, encrypt_agent=GOWIN); yosys: "Unimplemented compiler directive or undefined macro `pragma`". BitNet's oss70 build used a *stub* DDR (`board/oss/ddr3_stub.v`, fake 256-entry memory), not real DDR. |
| O4 | tang_ddr via stub | Not attempted (proves nothing about real DDR; BitNet's own attempt died in nextpnr placement at 123k cells) |

Open-flow DDR on GW5 would require the LiteDRAM `GW5DDRPHY` path
(exists upstream, used by LiteX `sipeed_tang_mega_138k` target) —
a separate multi-day port; not started.

## Hardware test results (E1/E3 bitstreams, 12.5 MHz core, 500 kbaud)

Host: `ZINC_SERIAL="socat - /dev/ttyUSB1,b500000,raw,echo=0"`;
programs built with the 5.5.0 switch. All runs via
`_build/default/bin/zinc.exe run <prog>.byte`.

Passing (correct output + clean halt, exit 0 unless noted):

- `hello` — "Hello, ZINC!", 428 instructions (matches Nexys blog count)
- `arith`, `intops`, `loop`, `fib`, `funs`, `modules`, `mutual`,
  `exn`, `switch`, `mutable`, `gc` (nostdlib set, all clean)
- `printf_test` — `fib 20 = 6765 (ok)`
- `lists_test`, `hashtbl_test`, `prims_test`, `hash_test`,
  `compare_test`, `objects_test`, `strings_test`
- `effects_test` — 47,087 instructions (blog: 47,091 on 5.5.2;
  5.5.0-compiled here), fibers exercised
- `boxed_test` — Int32/Int64/Nativeint results plausible, 6,806 host calls
- `overflow_test` — 393,748 instructions, clean halt
- `exit_test` — exit 3 as expected
- `uncaught` — `Fatal error: exception Uncaught.Boom(42)` as expected
- `gcstress` — 4,228,143 instructions, clean halt (0 collections
  reported: DDR-layout semispaces are ~8M words, so no GC triggered;
  the blog's 21 collections were on the small BRAM layout)

Failing:

- `calc_test` and single-expression variants — see below.

Also verified separately:

- **Load integrity**: replaying the `one` image load via raw protocol
  and peeking back all 5,800 data words: **0 mismatches**.
- **Synthetic streaming**: continuous bulk streams (6,000 code +
  4,000 data words; 200 back-to-back 16-word packets; bulk + `R`
  register packets) all pass on D1/E3 — **except** one early
  combined-stream attempt on D1 right after a flash, which wedged
  the board (no ping/peek replies, PMOD idle `00`). Wedges are
  intermittent and load-dependent; hello initially wedged at the
  post-load ping on D1 and on E1 pre-fix (?), but passes on E1/E3.
- Baud accuracy of the BL616 bridge measured ≤0.3% error at
  500k/1M/2M/115200.

## The calc_test divergence (main open bug)

Symptoms (deterministic across E1/E2/E3 placements and repeated runs):

- `one` (`1 + 2;`) prints `0` instead of `3` (6,509 instructions both runs)
- `three` (`1 + 2 * 3;`) prints `0` instead of `7`
- `div` (`-4 / 2;`) → uncaught `Division_by_zero`
- Full `calc_test` → Division_by_zero, 119 host calls, no stdout
- Native execution (`ocamlrun` 5.5.0) of the same .byte files: correct.

Bisect results so far:

1. **Machine-level Cyclesim** (core + 11/11 caches + perfect backing
   memory, host calls serviced in-process via direct memory
   accessors; temp driver `bin/calc_sim.ml`): **correct** (`3 \n`,
   76 host calls, halted). → Core/cache/host-engine *logic* is right.
2. **Board-level Cyclesim** (full Board: UART protocol bit-banged +
   Machine + caches + perfect backing behind dram wires; temp driver
   `bin/calc_board_sim.ml`): **wrong** (`0`, same 6,509 steps).
   → Bug is in the protocol/host-call path (Board SM, peek/load
   ports, `Protocol.cached_memory` flush/peek interaction), not in
   the bridge/DDR/timing.
3. Host-write logs (every `write_word` from `Host_calls.handle`)
   are **identical** in both sims for the first 543 writes; first
   divergence is write #544, a *consequence*: at host call #5
   (`caml_parse_engine` cmd=SEMANTIC_ACTION_COMPUTED) the core-passed
   `arg` is val_int(1)=`0x3` in Machine sim but val_int(0)=`0x1` in
   Board sim. I.e. the first semantic action (reading the parser
   value stack that the host wrote via flush in earlier calls)
   reads 0 on the board path.
4. `caml_int_of_string` receives correct lexemes (`"1"`, `"2"`)
   on hardware — lexer token values are right; corruption is in
   parser-stack values written by the host (`parse_engine` push)
   or read back by core actions.
5. **Flush verification** (board sim: peek back every word written
   by each host call right after its flush): with the ordering bug
   in the checker fixed, **0 mismatches** — flush writes land in
   board memory correctly (as read back through the peek path).
6. Full-memory dump comparison (words 0..20000 after halt, Machine
   sim vs Board sim): **done**. Only **5 words differ**, all parser
   stack slots: 9319 (machine 5/board 1), 12272 (7/1), 12274 (7/1),
   12282 (7/1), 12291 (33554483/33554480). These are downstream
   consequences of the divergent execution, not the cause.
7. **Await-peek test** (board sim; theory from `RECOMMENDATONS.md`
   §Assessment: `Await` peeks at `src/board.ml:429-432` capture
   `sp-1` the cycle `running` drops, before the cache's registered
   last write (`w_valid`) commits, and the same-address forwarding
   in `cache.ml` (`fwd_valid`) only fires on a same-cycle
   accept+commit coincidence):
   - First run compared await words against fresh peeks at `sp-1`
     and showed a uniform one-word shift on all 75 mismatching
     calls. That shift is **by design**: the board captures
     `peek_addr = sp-1` while `sp` is still pre-decrement, so await
     words start at the final `sp`, exactly matching the host's
     `known` seeding in `bin/zinc.ml` (and `test_board.ml`'s await
     test expects the same).
   - Re-run with the correct comparison base (`peek_block` at
     status `sp`): **0 mismatches across all 76 host calls.**
     The stale-await-peek theory is **refuted** in board sim.
     (Status-reply `sp` sampling is likewise consistent.)
8. **Flush verification, corrected**: the first verify run reported
   mismatches at 12214/12215/9522, but that was a bug in the checker
   (it iterated the consed write list newest-first, so "expected"
   was the *oldest* write per address). With the order fixed:
   **0 mismatches** — every host flush write lands in board memory
   (as read back through peeks immediately after the flush).
9. **E2 bitstream** (CLKDIV, read-retry, no write-verify, different
   placement): `one` execution **hangs forever** (core running,
   host times out) rather than completing with `0`. E3 (with
   write-verify) completes deterministically wrong. Placement-
   dependent hardware flakes exist on top of the deterministic
   board-path bug; don't use calc to judge them (per
   `RECOMMENDATONS.md` §5).
10. **D1 bitstream** (fabric divider, pre-retry bridge): wedged at
    post-load ping before producing a calc result — inconclusive
    for calc semantics.
11. Env/v_stack dump instrumentation: first attempt used the wrong
    env base (9512 instead of 9516 = 0x94b0/4) and mismatched
    sampling points (prep vs post-flush). Corrected rerun
    (both sims dump env fields + v_stack[0..3] after each of the
    first 8 host calls) was **in progress** when this was written.

12. **Root cause found** (theory from updated `RECOMMENDATONS.md`):
    `Protocol.cached_memory.read_word` chunk fills used
    `Hashtbl.set` for every word in the peeked 32-word chunk,
    overwriting values the host had just written in the same call
    (still queued for flush, so the board returns its *old* value
    for those addresses). `parse_engine` interleaves stack writes
    with reads of nearby addresses, so its writes were silently
    reverted in the host cache; subsequent host reads returned
    stale zeros → semantic actions computed with 0 operands.
    Fix (in `host/protocol.ml`): chunk fill now only stores words
    not already cached. **Board sim then computes correctly**
    (`one` prints `3`, halted cleanly). This code also serves the
    Nexys board — a pre-existing latent bug there (calc was never
    run on real Nexys hardware); worth reporting upstream.
    Machine sim passes because it never uses `cached_memory`.

**Separate hardware load-corruption issue** (found while verifying
the fix on hardware; E3 bitstream, host fix applied):

- Full `calc_test` on hardware now stops at pc 24 (unimplemented) /
  throws garbage exceptions, with 0 host calls — execution diverges
  immediately, suggesting corrupted *code* load.
- Raw-protocol load-integrity experiments for the calc image
  (68,607 code words, 5,827 data pairs, ~298 KB stream), classifying
  every mismatch as (address, expected, got):
  - Continuous load: **15 mismatches**. Paced 4 KB/10 ms: **69**.
    Paced 256 B/2 ms: **69** (same groups). Pacing does not fix it.
  - Group 1 (addr 4080–4085, heap string words): got `1,1,1,1,
    0x00fbcff0,0` instead of the string words. Deterministic
    addresses across all three load styles.
  - Group 2 (addr 16257008–16257013, just below main-stack base
    16257016): got *exactly* the Group-1 expected words. Offset
    16252928 = 0xF80000; both addresses share cache index 510
    (2048-line cache) with tags 0 (expected) vs 992 (landed) —
    words were written back to / filled from the wrong line.
  - Group 3 (fiber-record words at 16261108 + k·4096): from the
    4th record on, `got[a] = exp[a−4096]` (shifted by one record);
    first three have bit-flipped values.
  - Repeated peeks of mismatching addresses are *consistent*
    (`[1,1,1,1]` every trial) — memory content is wrong, peek
    replies are not corrupted. No byte-rotation patterns.
- Contrast: the smaller `one` image load-verified **clean**
  (0/5,800) earlier the same day, and calc loads via `zinc`
  executed sanely (119 host calls) three times before the host
  fix. Load corruption is intermittent and volume-dependent.
- Baud accuracy measured ≤0.3% at 500k. Per updated
  `RECOMMENDATONS.md`, a dropped UART byte fits poorly (it would
  rotate/shift the rest of a run; observed damage is isolated
  lines/records landing at wrong-but-related addresses).
  Leading candidates now: (a) cache tag/dirty corruption under
  sustained load (eviction write-back to wrong line address —
  fits Groups 1–2), (b) Board bulk-path word overrun
  (`bulk_data` single register overwritten when a cache stall
  exceeds one word time, 80 µs at 500 kbaud — fits Group 3's
  one-record shift less directly; needs long stalls from bridge
  retries, unproven), (c) bridge late-response confusion after
  read timeouts (two responses, second taken as next read's).
  Code-section corruption is unverifiable via the protocol (no
  code peek) but inferred from wild pcs.

Current best theory for the *sim* divergence (resolved): the
`cached_memory` chunk-fill overwrite above — confirmed by the fix.

Hardware load corruption — **root cause: bridge read-response slip**
(updated `RECOMMENDATONS.md` theory, confirmed):

- Check A (existing data, no run needed): the "bit-flipped" fiber
  record values at 16261108/16265204/16269300 are *exactly*
  `exp[a + 60·4096]` (self-pointers of slots 61/62/63), and the
  4084 value is slot 60's self-pointer (16502768) — every affected
  address shares cache index 510. Each fill returned the previous
  read's line.
- Check B (live hardware test on E3): wrote distinct lines A
  (4080), B (20464), C (36848) — same index 510 — then peeked in
  order. First peek at A returned **C's pattern** (the spare from
  C's write-verify read), then the slip burned off and later
  peeks were correct. Slip state itself persists across `X`
  resets (bridge not reset by core reset); it burns off only as
  spare responses are consumed by later reads, and a reflash/
  power cycle clears it outright.
- Mechanism: `Read_wait`/`Verify_wait` re-issued reads after 1024
  DRAM cycles. A merely-late first response (marginal 100 MHz
  paths) is accepted for the retry; its spare then answers the
  next read. In an ascending peek sequence every read returns
  the previous line — matching all classified groups.
- **Fix in `src/ddr3_bridge.ml`** (refined after review found the
  first spare-flag version would make every later read slow —
  perpetual discard/timeout/retry — and that the first bridge sim
  fake IP overwrote pending responses so it never truly tested
  the late case): first timeout expiry opens a drain window
  (late response accepted — same address, correct data, no flush
  needed); re-issue only on second expiry, setting `reissued`;
  when a re-issued read completes, answer the core then enter a
  Flush state (three variants by return destination) that ignores
  `rd_data_valid` until quiet for 1024 cycles. Flush also precedes
  retrying a write after a verify mismatch.
- **Bridge-only Cyclesim test** (now `test/test_bridge.ml`, six
  expect tests, queued fake IP, parameterized delayed-read number
  + dropped-write injection): passes — late1500 (drain accept, 1
  primer read, later reads 40 cycles with the registered-input
  pipeline), late3000 (re-issue + one-time flush, later reads
  normal), lost (re-issue, same), ordinary delayed read,
  verify-mismatch retry (`Flush_write`), and primer-mismatch
  retry (`Flush_primer`) all return correct data and later reads
  return to one command at normal latency. Not exercised: a spare
  arriving after the 1024-cycle quiet window (residual risk).
- **Bridge timing fix** (per updated `RECOMMENDATONS.md` §1): the
  failing `controller_clock` paths in E1+ builds mostly *end in
  our bridge* (started at IP output registers, through the
  256-bit compare in the wait states — up to 33 logic levels,
  20+ ns). `src/ddr3_bridge.ml` now registers `rd_data`/
  `rd_data_valid` once in the DRAM domain and splits the compare
  into per-word equality bits combined a cycle later
  (`rd_valid2_r`/`eq_r` pipeline). E6 build with this fix pending
  timing verification (goal: no failing paths ending in `zinc/`).
- Full `calc_test` in board sim with the `cached_memory` fix:
  **passes** (output `7 9 -2 / 42 80 0 / parse error / 5`,
  halted cleanly, 16,088 steps on the 5.5.0-compiled binary).
- E4 bitstream (spare-flag bridge) was **killed during its build**
  after the review; E5 (Flush bridge) routed, flashed, and
  **verified on hardware**: slip test clean (two rounds), calc
  load-integrity 0 mismatches, full suite passes. Residual risk:
  a spare arriving later than the 1024-cycle quiet window could
  still slip; writes whose verify-read is slipped compare
  against the wrong line and retry spuriously (harmless).

Resolved theories (kept for the record):

- Code-cache fill corruption for action bytecode: **not the cause**
  (instruction counts identical between sims; the divergence was
  host-side cache state, item 12).
- Genuine timing marginality: **separate, still present** — board
  sim reproduces the calc bug without any timing (host cache), and
  hardware additionally flakes (E2 hung where E3 completes;
  intermittent wedges). The bridge slip itself is timing-induced
  (late responses on marginal 100 MHz paths) but its *effect* is
  deterministic once slipped.

## OCaml toplevel on Tang (in progress)

Goal: run the unmodified OCaml toplevel (as on Nexys) over the
500 kbaud UART. Build: `ocaml-toplevel.byte` (3,692,502 bytes;
CODE 792,393 words) linked from the installed 5.5.0 compiler-libs
(`Topmain.main()` wrapped with `exit`), verified natively.

Blocker 1 — compressed `.cmi` (solved): opam-installed stdlib
`.cmi` files carry **zstd-compressed** marshal payloads (magic
`0x8495A6BD` at offset 12, VLQ header, zstd body; decompression
is a hook the compiler registers, absent in plain `ocamlrun` —
`Marshal.from_string`/`from_channel` both refuse). `host/intern.ml`
also rejects compressed objects. Fix used: convert a *copy* of
`~/.opam/5.5.0/lib/ocaml` to `/tmp/opencode/zinc-tang/ocamllib32`
(420 `.cmi`): walk objects (compressed data block + small header/
crcs/flags objects), zstd-decompress compressed bodies, synthesize
standard big-endian headers from the VLQ fields. Converter saved
at `/tmp/opencode/zinc-tang/convert_cmi.py`. First attempt treated
the file as one compressed object and dropped the trailing small
objects ("truncated object" on the second `input_value`); the
object-walking version verifies clean (object boundaries walk to
EOF; host `Marshal.from_string` accepts the converted stdlib.cmi).

Blocker 2 — wild jump during startup (open):

- Hardware (E5 and F4 placements, identical failure): image loads
  (993,710 words; data-section peek-verify **0 mismatches** in a
  raw-protocol replay), startup reads `.cmi` files successfully
  (248 host calls, heap ~785k words), then core jumps to
  **pc 825428** (beyond 792,393-word code) and halts unimplemented
  — deterministic across placements, runs and stdin variants.
  No banner printed. Placement-independence rules out marginal
  timing as the primary cause.
- Machine-level sim (temp `bin/toplevel_sim.ml`, since deleted;
  perfect backing memory, real file I/O): passes the hardware
  divergence point, runs to 738 host calls / ~85M cycles, then
  also jumps beyond code and sleds through zero-filled memory
  (ACC0s) without halting. Different divergence points in sim vs
  hardware suggest a shared underlying cause whose manifestation
  depends on memory timing (fill latencies differ), or two
  separate issues. Sim rerun with full host-call logging +
  1M-cycle pc progress was in progress when this was written
  (`/tmp/opencode/zinc-tang/toplevel_sim4.log`).
- Theories: corruption of heap objects built by `Intern` during
  `.cmi` reading at toplevel scale (sim and hardware share the
  host code); code-cache fill corruption under heavy thrashing
  (792K code through 16K cache); a 5.5.0-vs-5.5.2 toplevel build
  difference (author's Nexys toplevel was built from the 5.5.2
  source tree — a from-source 5.5.2 toplevel build is the
  fallback comparison). Load integrity of the data section is
  verified clean, so corruption is during execution.

## Current board state

- Flash: **F4** bitstream (E5 recipe + `init_done` fix; CLKDIV ÷4,
  12.5 MHz core, 500 kbaud, 16K-word caches, Flush bridge; timing:
  core clock 14.90 MHz achieved clean, controller clock
  IP-internal failures as in all placements). F4 was flashed for
  the toplevel session (in progress when this was written);
  before that E5 was flashed with the core halted cleanly after
  `gcstress` (PMOD `d0`).
- Hardware verification on E5: three-line slip test clean over
  two rounds; calc load-integrity **0 mismatches** (continuous
  load); full `calc_test` correct (`7 9 -2 / 42 80 0 / parse
  error / 5`, 16,088 instructions); full 25-program suite passes
  with instruction counts identical to E1/E3 runs.
- Recovery from any wedged state: any `zinc run` (sends `X`
  reset first), or plain JTAG reflash. No replug needed unless
  the BL616 UART wedges again (then: replug MCU cable → reflash
  immediately).

## Code changes so far (uncommitted, on `master`)

Tracked modifications:

- `src/board.ml` — extracted `Board.create_impl` returning an
  `internal` record (LED bus, UART TX, display value, core flags,
  DRAM port); `create_with`/`create`/`create_top` behaviour and
  API unchanged for Nexys/tests.
- `src/board_tang.ml` (new) — Tang BRAM top: fabric ÷4 clock
  (12.5 MHz), POR counter reset, PMOD-DTx2 status display
  (E2/E1/E3/A1/B1/D0/counter), fault-dimmed LED.
- `src/board_tang_ddr.ml` (new) — Tang DDR3 top: CLKDIV ÷4 hard
  macro core clock (12.5 MHz), 16K-word caches, PMOD + `C0`
  calibrating code, CSR stubbed.
- `src/ddr3_bridge.ml` (new) — cache-line (256-bit) bridge to the
  Gowin DDR3 IP user port: toggle handshake across clock domains,
  calibration latch + 42 ms post-calibration wait + primer
  write/read-verify, per-read timeout/retry, per-write
  read-back-verify/retry.
- `src/pmod_dtx2.ml` (new) — Hardcaml PMOD-DTx2 driver (2-digit,
  rotate-180 font remap; scan 2^17 at 50 MHz).
- `bin/generate.ml` — added `tang_bram`, `tang_ddr` designs.
- `bin/zinc.ml` — poll `dram_ready` for ~5 s before falling back
  to Nexys `Ddr_init` (Tang bridge asserts it itself).
- `fpga/gowin.sh` (new), `fpga/gowin_build.tcl` (new, adapted from
  tang-notes MIT), `fpga/timing_summary.py` (new, adapted),
  `fpga/tang.cst`, `fpga/tang.sdc`, `fpga/tang_ddr_top.v`,
  `fpga/tang_ddr.cst` (Sipeed DDR3 cst with PMOD0 section).
- `Tang138K_port.md`, this `STATUS.md`.

Temporary diagnostic files (**deleted** as part of housekeeping
once the fixes landed):

- `bin/calc_sim.ml`, `bin/calc_board_sim.ml`, `bin/dump_image.ml`,
  `bin/bridge_sim.ml` and their `bin/dune` entries — removed;
  `bin/dune` restored to the committed version.
- `host/host_calls.ml` debug prints — reverted (`git checkout`).
- The `cached_memory` regression test lives in
  `test/test_board.ml` ("chunk fill keeps pending writes";
  verified passing via `dune runtest test/test_board.ml` with a
  placeholder `tools/i686/ocamlrund` — remove that placeholder
  before running the real lockstep suite, which needs the real
  32-bit runtime built by `tools/build-ocamlrund-i686.sh`).
- Scratch builds/spikes live in `/tmp/opencode/zinc-tang/`
  (uart spikes, RAM spike, all vendor/open build dirs s1–s4, D1/D2,
  E1/E2/E3/E5 with logs and .fs files, calc variant .byte files,
  image dumps, write logs `wm.txt`/`wb.txt`, debug logs, sim logs).

## How to build/run the current best bitstream (E5 configuration)

```sh
# Generate + vendor build. fpga/gowin.sh encodes the winning
# recipe for tang_ddr (PLACE_OPT=0 ROUTE_OPT=0, canonical SRC
# order); routing is still a lottery (~1-in-4 with defaults was
# observed across attempts; the winning combo routed first try
# three times: s3, E1, E3, E5 builds share it).
./fpga/gowin.sh tang_ddr --no-load   # synth+P&R, may fail routing; retry

# Flash (note: env must be clean or openFPGALoader breaks)
env -u LD_LIBRARY_PATH -u LD_PRELOAD \
  openFPGALoader -b tangmega138k fpga/build-gowin/tang_ddr/tang_ddr/impl/pnr/tang_ddr.fs

# Run on the board (500 kbaud!):
ZINC_SERIAL="socat - /dev/ttyUSB1,b500000,raw,echo=0" \
  _build/default/bin/zinc.exe run <prog>.byte
```

If UART is silent after flashing: replug MCU cable → reflash →
retry. PMOD0 codes: `C0` calibrating/priming, `00` idle+DDR ready,
`b1` running, `A1` host-call wait, `d0` halted clean, `E1` uncaught,
`E2` unimplemented opcode, `E3` out of memory, otherwise low byte
of instruction count / host-set display value.

## Next steps (suggested order)

0. **Toplevel wild-jump bisect**: read the full-logging sim rerun
   (`toplevel_sim4.log`) to find the first host call / pc where
   sim execution departs from sanity (compare against hardware's
   248-call point); check F4 hardware session outcome. If sim and
   hardware diverge at the same *unit load*, suspect Intern-built
   structures (compare heap objects after that unit's `.cmi` read
   in sim vs expected). Fallback comparison: build the toplevel
   from OCaml 5.5.2 sources (as the author did for Nexys) and
   retry — eliminates 5.5.0-linkage differences.
1. **Sim divergence — resolved.** Root cause was the host
   `cached_memory` chunk-fill overwrite (item 12); env/v_stack
   dump instrumentation is obsolete and was dropped mid-rerun.
2. **Hardware load corruption — resolved/verified.** Bridge
   read-response slip (checks A+B); refined Flush fix verified
   in bridge-only sim (three cases + write/verify/primer flush
   paths, `bin/bridge_sim.ml` since deleted — consider restoring
   it as a `test/test_bridge.ml` regression test per
   `RECOMMENDATONS.md`) and on hardware with E5 (slip test clean
   ×2 rounds, calc load-integrity 0 mismatches, full suite).
   Optional follow-ups: sticky read-timeout counter in `status`
   (no free bits — needs protocol thought) or PMOD display of
   timeout counts, to observe timeout frequency; keep
   data-section load verification in the test routine (code
   section has no protocol peek — verify by execution).
3. **Regression tests** (`RECOMMENDATONS.md` #2): `cached_memory`
   chunk-fill test added to `test/test_board.ml` and verified
   passing here (with a placeholder runtime; lockstep tests
   excluded). Bridge sim tests were run from a temp driver
   (now deleted) — restoring them as a proper test is open.
4. Optionally run `calc_test` on a Nexys-config sim (Board + DDR
   layout) to confirm the `cached_memory` bug is pre-existing
   there (`RECOMMENDATONS.md` #4) and worth reporting upstream
   (the fix in `host/protocol.ml` already applies to both).
5. **Placement lottery automation**: winning vendor options
   (place0/route0, canonical SRC order) are now folded into
   `fpga/gowin.sh` for `tang_ddr`. Still optional: a sweep
   wrapper that tries N configs and keeps the first that routes
   *and* passes timing (core clock clean; controller clock
   IP-internal failures appear unavoidable and tolerable with
   bridge retries).
6. Clock speed: try CLKDIV ÷2 (25 MHz core, 1 Mbaud) once a
   placement achieves >25 MHz core Fmax (E1/E2/E3/E5 achieved
   16–18 MHz at 12.5 MHz constraint — placement-dependent);
   or keep 12.5 MHz (works, ~4× slower than Nexys).
7. Open-flow BRAM build as a fallback/parallel track (needs
   nextpnr routing convergence at 256 BSRAM — timed out at 40 min;
   smaller layout or longer timeout).
8. LiteDRAM-GW5 open-flow DDR — only if vendor flow becomes a blocker.
9. Cleanup: **done** (temp drivers deleted, `bin/dune` restored,
   `host/host_calls.ml` reverted, winning vendor options folded
   into `fpga/gowin.sh`). Still open: run `dune build @runtest`
   in an environment with a real `tools/i686/ocamlrund` (day10
   container) to confirm no sim regressions from the Board
   refactor (the `cached_memory` regression test was verified
   here with a placeholder runtime, lockstep tests excluded by
   construction); commit the `host/protocol.ml` fix on its own
   and send upstream; rebuild bitstream once more to pick up the
   `init_done`/`Flush_primer` source fix (E6, optional — E5 is
   verified working); update `README.md` with Tang instructions;
   update `Tang138K_port.md` phase checkboxes.

## References

- `RECOMMENDATONS.md` (this repo, spelling as-is) — iterated
  read-only analysis (three updates): first pointed at the
  `Await` peek (`src/board.ml:429-432`, tested and refuted),
  then at the `cached_memory` chunk fill (confirmed + fixed),
  then at the bridge read-response slip (confirmed + Flush fix).
  Its housekeeping items (fold winning options into
  `fpga/gowin.sh`, delete temp drivers, regression tests) are
  tracked in Next steps above.
- Project write-up: https://www.tunbury.org/2026/12/02/zinc-fpga/
- Plan: `Tang138K_port.md` (this repo)
- Board/toolchain/DDR3 field notes: `../tang-console-138k-notes/`
  - `docs/01-board-and-connection.md` (pins, UART wedge, MCU port)
  - `docs/03-ddr3-bringup.md` (Gowin DDR3 IP: pll_stop, async clock
    groups, single-cycle writes, post-calibration write-loss window)
  - `docs/04-gowin-synthesis-pitfalls.md` (silent synth mismatches)
  - `docs/06-pmod-dtx2.md` (PMOD-DTx2 rotation fix)
  - `examples/ddr3_selftest/` (known-good minimal DDR3 bring-up)
  - `tools/gowin_build/` (headless gw_sh flow)
- BitNet Tang work (same board): `../bitnet-kv260/hardware/tang/`
  - `ENVIRONMENT-TANG.md` (toolchain paths, vendor P&R quirks,
    source-order sensitivity, timing-report reading guidance)
  - `board/ddr3_1v4_hs.cst` (Sipeed DDR3 constraints + PMOD1)
  - `board/ip/` (generated Gowin DDR3 + PLL IP; encrypted)
  - `board/oss/ddr3_stub.v` (open-flow stub, *not* a controller)
  - `board/oss_build/oss70/` (failed open-flow DDR# attempt: yosys OK,
    nextpnr placement failed at 123k cells)
  - `ddr_window/` (DDR3 read-window experiment, PMOD example)
- PMOD0 pinout: LiteX `litex_boards/extensions/sipeed.py`
  (`TangConsoleDock` connector order) + Sipeed Console schematic
  (`PMOD0_IO0..7` net names) + LiteX `sipeed_tang_console.py`
  (J0 connector balls).
- BL616 dual-mode / FTDI emulation: Sipeed wiki "Update debugger";
  nand2mario TangCore docs (MCU-FPGA UART at 2 Mbps in standalone
  mode); pepijndevos/bl616_dirtyjtag (partner-firmware handoff).
- Open-flow DDR on Gowin (GW2A only so far): Apicula issue #701
  (Juste-Leo2, Dec 2026) + PRs #704–706 — GW2A primitives, not
  applicable to GW5AST-138C directly.
- LiteDRAM GW5A: `litedram/phy/gw5ddrphy.py` (upstream LiteDRAM),
  LiteX target `litex_boards/targets/sipeed_tang_mega_138k.py`.
- Gowin GW5AST-138 resources: datasheet DS1239 (138,240 LUT4,
  340×18Kb BSRAM, 298 DSP 27×18, SDP32 = 512×32 modes).
