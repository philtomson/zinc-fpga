# Porting ZINC to the Sipeed Tang Console 138K — implementation plan

Status: **plan only, no code written yet.** Written 2026-12-12 against
`master` at commit `e233c7c` ("Conformance: 161 of 215 with boxed
arithmetic in hardware") and `../tang-console-138k-notes`.

Background: [tunbury.org/2026/12/02/zinc-fpga](https://www.tunbury.org/2026/12/02/zinc-fpga/),
`README.md` in this repo, and the field notes in
`../tang-console-138k-notes/`.

## Verdict

**Feasible.** High confidence for the block-RAM variant (phase 1),
medium-high for the DDR3/cached variant with toplevel parity (phase 3).
The core and host code need no changes; the work is clocking, top-level
I/O, constraints, one RAM-inference check, and a DDR3 bridge adapter.

The usual argument — "the Tang 138K has more LUTs than the A7" — is
directionally right but is **not** the deciding factor:

- Logic is not the binding constraint on either board. ZINC uses ~20K
  of the A7's 63,400 LUTs (31%, DDR build).
- The real constraints are BRAM block geometry/count, DSP inference for
  the pipelined multiplier, DDR3 controller behaviour, and whether the
  shared UART RX pin works bidirectionally at 2 Mbaud.

## Resources: XC7A100T (Nexys A7-100T) vs GW5AST-138C (Tang Console 138K)

| Resource | XC7A100T | GW5AST-138C | ZINC current use |
|---|---|---|---|
| Logic | 63,400 LUT6 | 138,240 LUT4 | ~20K LUT6 (DDR build, 31%) |
| Flip-flops | 126,800 | 138,240 | — |
| Block RAM | 135 × 36 Kb ≈ 4,860 Kb | 340 × 18 Kb = 6,120 Kb, +1,080 Kb SSRAM (C-device; our part is C) | BRAM build: 128/135 RAMB36. DDR build: ~70 |
| DSP | 240 × DSP48E1 (25×18) | 298 × (27×18) | A few (MULINT, hash/box constants) |
| DRAM | 128 MiB DDR2 ×16 | 1 GiB DDR3 ×32 (2 chips, verified in `../tang-console-138k-notes/examples/ddr3_capacity`) | Only 64 MiB data + 4 MiB code (`Layout.ddr`, `isa/layout.ml`) |
| Clock in | 100 MHz | 50 MHz (ball V22) | Core runs at 50 MHz — **the Tang input already is 50 MHz** |
| Front panel | 16 LEDs, 8-digit 7-seg, switches, button | 1 LED (V13), 1 key (F4, bank 7 @1.5 V, untested in notes), PMOD1/PMOD0 | `Board.O` drives all of it — needs remapping (see PMOD below) |
| Toolchain | Vivado (official timing) / openXC7 (BRAM only) | Gowin IDE V1.9.12.03, already installed at `/home/phil/tools/gowin/` (see `../bitnet-kv260/hardware/tang/ENVIRONMENT-TANG.md`); an open Yosys/nextpnr-gowin flow also exists locally (`../bitnet-kv260/hardware/tang/Makefile`) | Vendor flow is the plan for DDR3 |

Caveats behind the headline numbers:

- **LUT4 ≠ LUT6.** 138K LUT4 is maybe ~1.3–1.6× the *usable* logic of
  63K LUT6, not 2.2×. Still ample: even a pessimistic 2× LUT4 inflation
  of the current design (~40K) is ~29% of the Tang.
- **BRAM geometry is the tight resource.** The BRAM layout
  (96K×32 code + 32K×32 data, `isa/layout.ml:73`) takes 128 RAMB36s on
  Xilinx (1 per 1024×36) but ~256 of 340 Gowin BSRAMs, because an 18 Kb
  BSRAM in SDP32 mode holds only 512×32. Worse, Gowin IDE ≥1.9.10 by
  default **converts each SDP32/36 into two SDP16/18s**, which would
  double that to ~512 > 340. The P&R setting *"Convert SDP32/36 to
  SDP16/18 = False"* (requires VCC ≥ 0.9 V; our C part is 0.9/1.0 V)
  must be set and the result verified in the synthesis resource report.
  The DDR/cached variant needs half as much BRAM (two 32K-word caches
  ≈ 128 SDP32 blocks + tags), so it is *less* BRAM-stressed.

## What ports unchanged

The bulk of the repo is pure Hardcaml/OCaml and vendor-agnostic:

- `src/core.ml` (the 2,972-line bytecode machine), `isa/`, all of
  `host/` (host calls, marshal/intern, heap, protocol), `sim/`
  lockstep tests, `conformance/`.
- `src/cache.ml` and the cached path in `src/memory.ml`: already
  written against an abstract backing port — 256-bit lines,
  `mem_ready`/`mem_rvalid`, core stalls on miss. This is exactly the
  shape of the Gowin DDR3 user port (one 256-bit word per command).
- `Board.create_with` (`src/board.ml:135`): already parameterized by
  layout, memory kind and optional DRAM. The host selects
  `Layout.bram` vs `Layout.ddr` from the status `has_dram` bit
  (`bin/zinc.ml:120`), so a Tang BRAM board needs **no host changes**.
- `src/uart.ml` + `host/protocol.ml`: unchanged. 50 MHz ÷ 25
  clocks/bit = 2 Mbaud exactly, the same divisor the Nexys top uses
  (`src/board.ml:493`). Host default serial command is already
  `socat - /dev/ttyUSB1,b2000000,raw,echo=0` (`bin/serial.ml:11`),
  which is what the Tang's FT2232 (MCU USB-C port) enumerates as.
  No Raspberry Pi needed: run `zinc` on this machine, where the board
  is plugged in.

## What must be written new

1. **Clocking.** `src/clocking.ml` instantiates `MMCME2_BASE` + `BUFG`
   by name — Xilinx-only. BRAM variant: delete it; feed the 50 MHz
   input directly to the core (no PLL, no `LOCKED`). DDR variant:
   vendor `Gowin_PLL` IP for the 400 MHz memory clock (see below).
2. **Top-level I/O.** `Board.I/O` (CLK100MHZ, CPU_RESETN, 16 LEDs,
   8-digit 7-seg) → Tang pins: `clk` V22, `uart_rx` V14, `uart_tx`
   U15, `led` V13, PMOD1 display (below). Plan: refactor
   `create_with` to expose the LED bus and the display/`shown` value
   as signals; Nexys `Board` and new `Board_tang` become two thin
   pin-mapping wrappers over it.
3. **Reset.** The Tang key (F4) sits in a 1.5 V bank and is untested
   in the notes. Options, in order of preference: verify the key in
   phase 0 and use it; else rely on Gowin FF power-on init-to-0
   (consistent with Hardcaml's clear-to-0 register assumptions, and
   BRAMs also init to 0, which cache validity bits depend on — same
   assumption as the Nexys cached design) plus the existing UART `'X'`
   core reset (`src/board.ml:29`).
4. **Constraints + build script.** `fpga/board.xdc` → `.cst` +
   `.sdc` (pins from tang-notes doc 01; `create_clock` 20 ns).
   `fpga/build.sh`/`openxc7.sh` → `fpga/gowin.sh`, modelled on
   `../tang-console-138k-notes/tools/gowin_build/` (`run_gowin.sh`
   environment isolation + `build.tcl` NAME/TOP/SRC pattern, part
   `GW5AST-LV138PG484AC1/I0`, device version C). Two traps from the
   notes: Gowin does **not** fail the build on negative slack — parse
   `timing_summary.py` output every build; and Gowin's
   `LD_LIBRARY_PATH` must stay in a subshell or it breaks
   `openFPGALoader` (docs 01/02). Flash with
   `openFPGALoader -b tangmega138k <design>.fs` (SRAM, volatile —
   same workflow as Nexys).
5. **DDR3 bridge (phase 3 only).** Replace LiteDRAM
   (`ddr/build/gateware/`, `src/board_ddr.ml`, the Wishbone/CSR side
   of `src/dram_bridge.ml`, and `host/ddr_init.ml`'s host-side read
   levelling) with an adapter to Gowin's
   `DDR3_Memory_Interface_Top`. The cache-facing side (256-bit line +
   toggle handshake) keeps its shape; the DRAM side is rewritten to
   vendor rules from tang-notes doc 03:
   - address: cache line *n* (word address ÷ 8) → Gowin address
     `n << 3` (32-bit units), one 256-bit word per command;
   - writes: **single-cycle** `cmd_en` + `wr_data_en` only when
     `cmd_ready && wr_data_rdy` are both already high (a held
     `cmd_en`, LiteDRAM-style, gets writes accepted multiple times);
   - reads: hold `cmd_en` with `cmd=001` until `cmd_ready`;
     ~29 cycles latency at the 100 MHz user clock, one read in
     flight (measured 114 MB/s on this board — same serialized
     pattern as the existing bridge, and ample: the toplevel session
     spends ~1 s in-core of 31 s, UART/host calls dominate);
   - clocking: memory-clock `enclk` follows the IP's `pll_stop`
     (`enclk = !rst_n || pll_stop`), PLL never reset, controller
     reset released a few cycles after `pll_lock`;
   - SDC: memory/controller/system clocks in **asynchronous clock
     groups** or reads silently never return;
   - latch `init_calib_complete` (it toggles during training);
   - wait ≥21–42 ms after calibration, plus a primer write/read of
     word 0, before enabling traffic: a large design in doc 03 §4
     silently lost writes in a post-calibration window even though
     the minimal self-test never reproduced it — assume ZINC counts
     as "large", and verify at bring-up;
   - `W`/`Q` CSR commands become stubs (answer `k`/0); the host
     polls the status `dram_ready` bit instead of running
     `Ddr_init` (keep the Nexys path: poll first, fall back to
     `Ddr_init.run` if the bit never sets, `bin/zinc.ml:121`).
   Vendor IP is **not redistributable and must not be committed**:
   generated copies already exist locally at
   `../bitnet-kv260/hardware/tang/board/ip/{ddr3_memory_interface,gowin_pll}/`
   (file list in `../bitnet-kv260/hardware/tang/ddr_window/build.sh:8`);
   the build script references them by path/env var, like
   `VIVADO_SETTINGS` today.
6. **PMOD-DTx2 display** — see next section. Phase 1, not optional:
   it is the Tang's only real front-panel output.

## Front panel: PMOD-DTx2 on PMOD1

Proven on this exact board/module in `../bitnet-kv260`
(`hardware/tang/ddr_window/pmod_dtx2.v`, and inlined in
`hardware/tang/board/board_ddr_top.v:1298–1348`; also in
`../tang-console-138k-notes/examples/pmod_dtx2/`, MIT):

- Driver: 8-bit value → two hex digits; scan 2¹⁷/50 MHz ≈ 381 Hz per
  digit; segments active-low `{G,F,E,D,C,B,A}`; **ROTATE180 font
  remap mandatory** (module mounted rotated 180° on PMOD1: A↔D,
  B↔E, C↔F, G unchanged — without it `d0` reads as `P0`).
- Pins (Console PMOD1): `pmod_seg[0..6]` = D22, E22, E21, F20, F19,
  W19, W20; `pmod_sel` = D21; LVCMOS33, DRIVE=8, BANK_VCCIO=3.3.
  The BitNet copy of `ddr3_1v4_hs.cst` already includes these lines
  appended to Sipeed's DDR3 pins — reusable for phase 3.

**Plan:** port the driver to Hardcaml (~25 lines in the style of
`src/seven_seg.ml`: 2-digit scan, hex font mux, rotate-180 remap),
so the phase-1 top is pure Hardcaml and the font is exhaustively
testable in Cyclesim. The phase-3 Verilog wrapper passes the pins
through. (Fallback: instantiate `pmod_dtx2.v` copied into `fpga/`.)

**Status codes** — adopt BitNet's two-character language, computed
by a priority encoder in the 50 MHz core domain (`init_done`
synchronized 2FF + sticky latch, as in `src/board_ddr.ml:105`):

| Code | Meaning | Source |
|---|---|---|
| `C0` | DDR3 calibrating (DDR build) | `!calib_ready` (latched) |
| `C1` | Post-calibration wait / priming | bridge FSM |
| `A1` | Paused on a host call | `core.host_call` |
| `b1` | Running | `core.running` |
| `d0` | Halted cleanly | `core.halted` |
| `E1` | Uncaught exception | `core.uncaught` |
| `E2` | Unimplemented opcode | `core.unimplemented` (opcode in UART status) |
| `E3` | Out of memory | `core.out_of_memory` |
| `xx` | Idle: low byte of display/steps counter | `shown[7:0]` |

Priority: faults > C0/C1 > A1 > b1 > d0 > counter. `A1`↔`b1`
flicker during host-call-heavy programs is useful progress
indication. LED V13: dark normally; on any `E*` fault, dimmed PWM
(`pwm_cnt < 2` of 16, as in `board_ddr_top.v:1313` — full drive is
very bright). The host-set display register (`'R' 4`, used by
`zinc -g` results) still works semantically: it drives the counter
shown when idle.

## Phased implementation

### Phase 0 — spikes / de-risking (½–1 day; each item is a gate)

1. Toolchain sanity: build + flash tang-notes'
   `examples/ddr3_selftest` unmodified via the notes'
   `tools/gowin_build` flow. (Gowin IDE V1.9.12.03 already installed
   at `/home/phil/tools/gowin/`; no download needed.)
2. **Bidirectional UART at 2 Mbaud on V14/U15.** Biggest unknown:
   notes doc 01 verified TX only (115200) and left RX unused because
   V14 is "shared with JTAG and the BL616". A ping/echo micro-design
   settles it. Fallback if RX is unusable with JTAG attached: route
   RX to a PMOD0 pin with an external USB-UART dongle.
3. **RAM inference spike:** synthesize `Memory.create` at BRAM
   layout (96K+32K words) standalone (`SYNTH_ONLY`); read BSRAM
   count with the SDP32-conversion setting off/on; on hardware,
   test read-before-write collision semantics (the contract in
   `src/memory.ml:1`) and check what the 2-read-port tag RAM and
   `multiport_memory` dirty bits (`src/cache.ml:152,170`) become in
   the netlist. Exit: ≤340 BSRAM, or a resized layout decided.
4. Key/reset and LED spot checks.

**Phase 0 results (2026-12-12, on the real board):**

- The "FT2232" is a BL616 running Sipeed's partner firmware
  (serial `2025041420`, the latest Console build) emulating an FTDI.
  Its UART channel wedges in the **FPGA→host direction only** after
  most flashes, while JTAG and host→FPGA keep working (verified with
  a diagnostic design whose PMOD display counted received bytes:
  10/10 received at 115200 while the host saw nothing). **Fix:
  unplug/replug the MCU cable, then immediately reflash** (replug
  power-cycles the board, wiping SRAM config). After that sequence,
  bidirectional UART verified at 115200 **and 2 Mbaud** (gate 1 ✓).
  `fpga/gowin.sh` carries this note in its header.
- The PMOD-DTx2 on this unit is in **PMOD0**, not PMOD1. PMOD0 balls
  (from LiteX's `TangConsoleDock` + Sipeed schematic `PMOD0_IO0..7`):
  A=E18, B=F18, C=C22, D=G22, E=G21, F=V18, G=V19, Sel=B22 — verified
  on hardware with a counter display test. `fpga/tang.cst` uses
  PMOD0; PMOD1 balls are noted there as a comment.
- RAM spike (96K×32 code + 32K×32 data, Hardcaml pattern): inferred
  cleanly to **256 BSRAM** (limit 340), no SDP-conversion blow-up in
  IDE 1.9.12.03 (gate 3 ✓ for inference; read-before-write collision
  semantics still to be exercised by running programs).
- Key/reset (gate 4): F4 places fine at LVCMOS15; polarity/function
  untested. Phase 1 uses a power-on reset counter instead and does
  not bring the key out.

### Phase 1 — BRAM-only Tang board (main port, ~2–4 days incl. bring-up)

- Refactor `src/board.ml`: extract pin-independent protocol/machine
  from `create_with` (expose LED bus + `shown` value); Nexys
  `Board.O` behaviour unchanged.
- New `src/board_tang.ml`: `clk` (50 MHz, direct), `resetn`,
  `uart_rx`, `uart_tx`, `led`, `pmod_seg[7]`, `pmod_sel`; call the
  extracted core with `~clocks_per_bit:25`, `Layout.bram`,
  `Machine.Bram`. Includes the PMOD driver + status encoder above.
- `bin/generate.ml`: add `tang_bram`.
- `fpga/tang.cst` (+ PMOD lines), `fpga/tang.sdc` (20 ns clock),
  `fpga/gowin.sh` (generate Verilog → `gw_sh` build per tang-notes
  tools → timing-summary check → `openFPGALoader -b tangmega138k`).
- No host changes. Run `zinc` locally (default serial already
  targets `/dev/ttyUSB1`).
- **Verify ladder:** `zinc ping` → `hello.byte` → fib / gcstress /
  hashtbl / effects test programs, with **instruction and cycle
  counts identical to simulation** (the criterion used on Nexys) →
  conformance subset. Expect Nexys-BRAM-level limits (small
  semispaces, `Layout.bram`).
- **Exit criteria:** correct results on the ladder, counts match
  sim, ≥0 slack at 50 MHz in the vendor timing report, ≤340 BSRAM.

### Phase 2 — simulation-parity hardening (parallel with phase 1)

- `dune build @runtest` (Cyclesim incl. `test/test_board.ml`,
  which drives `create_with` directly) passes unchanged after the
  refactor.
- Strict elaboration of generated Verilog (`iverilog -g2012`);
  treat Gowin warnings EX3638 (implicit nets) and EX3792
  (truncated literals) as errors.
- Audit generated RTL against tang-notes doc 04's synthesis
  pitfalls — especially multiple writes to one array in a single
  cycle being silently dropped if the array maps to distributed
  RAM (watch `line_buf` writes in `src/cache.ml` evict/fill paths);
  check RAM mapping in the **full design's** `.vg` netlist
  (`examples/synth_pitfalls/check_ram_mapping.sh`).
- Gate-level replay (tang-notes doc 05) for Memory/Cache only if
  board behaviour diverges from sim.

### Phase 3 — DDR3 cached Tang (toplevel parity, ~3–6 days)

- New `src/board_tang_ddr.ml` mirroring `src/board_ddr.ml`, but:
  direct 50 MHz core clock; DRAM side = new `src/ddr3_bridge.ml`
  implementing the vendor protocol above (core-side 256-bit line +
  toggle handshake pattern retained from `src/dram_bridge.ml`;
  beat-collection logic dropped — one command per line);
  boot sequencer: latch calibration → 42 ms wait → primer →
  assert `init_done`.
- `fpga/tang_ddr_top.v` wrapper (same pattern as
  `fpga/zinc_ddr_top.v`): Hardcaml `zinc_tang_ddr` + `Gowin_PLL` +
  `DDR3_Memory_Interface_Top` + PMOD pins. Instance/path names must
  match the SDC clock-group references
  (`u_ddr3/gw3_top/u_ddr_phy_top/fclkdiv/CLKOUT`).
- Constraints assembled by the build script (not committed as one
  file): Sipeed `ddr3_1v4_hs.cst` (via the local BitNet copy, which
  already appends PMOD) + board-specific SDC with async clock
  groups from tang-notes doc 03.
- Cache sizes start at `code/data_index_bits = 12` (32K words each,
  the timing-proven Nexys choice).
- Host: `bin/zinc.ml` polls `dram_ready` before loading (fallback
  to `Ddr_init.run` preserves Nexys). `host/ddr_init.ml` retired
  for Tang only.
- A `ddrtest`-equivalent check through the normal protocol: write
  address-derived patterns over the used range via cache
  peek/poke, read back, compare (catches the post-calibration
  write-loss class of bug before any real program does).
- **Exit criteria:** hello world from DDR3; toplevel session
  (`1 + 2;;`, `fib`) matching Nexys behaviour; conformance at or
  above the 161/215 baseline in `conformance/results.md`.

### Phase 4 — optional polish

- Burn `.fs` to onboard flash for standalone boot.
- Raise core clock (PLL to 100 MHz core; adjust
  `clocks_per_bit` to 50) if phase-1 timing slack is comfortable.
- Enlarge `Layout.bram` using SSRAM for tags/dirty/FIFO, or a
  larger DDR layout (only 68 MiB of the 1 GiB is used today).
- Open-source flow (Yosys + nextpnr-gowin) for the BRAM variant.
- Longer-term, unrelated: the GW5AST hard RISC-V (AE350) could in
  principle host the host-call side instead of an attached PC —
  a separate project, not part of this port.

## Risk register

| Risk | Likelihood | Mitigation |
|---|---|---|
| UART RX (V14) unusable at 2 Mbaud alongside JTAG | Unknown — phase-0 gate | PMOD0 RX + dongle fallback |
| BSRAM count blow-up (SDP conversion, tag RAM duplication) | Medium | Phase-0 spike; conversion setting; DDR variant needs half the BRAM; shrink layout |
| Multiplier timing (31-bit MULINT vs 27×18 DSPs; A7 DDR build ended at +0.016 ns slack at 50 MHz) | Medium | 50 MHz is modest; extra pipeline stage is cheap (`Multiply*` states, `src/core.ml:1502`); verify DSP inference in netlist; fall back to 25 MHz core (PLL) if needed |
| Post-calibration DDR3 write loss in a large design | Low–medium | 42 ms wait + primer + boot verify pass |
| Gowin synthesis↔simulation mismatches (doc 04) | Medium over a long phase | Phase-2 audits; on-chip status codes; gate replay if needed |
| Synthesis hang on large truth-table ROMs (doc 02) | Low | Watch tech-mapping time; Hardcaml mux trees are case tables |
| FT2232 UART wedges after flashing (doc 01) | Certain, benign | Replug MCU cable before debugging; note in runbook |
| `has_dram`/`W`/`Q` stubs confuse Nexys host path | Low | Poll-then-fallback in `bin/zinc.ml`; stubs answer immediately |

## Files to add/change (prospective)

| File | Phase | Change |
|---|---|---|
| `src/board.ml` | 1 | Extract pin-independent core; expose LED bus + display value |
| `src/board_tang.ml` | 1 | Tang top: direct 50 MHz, LED, PMOD-DTx2 + status encoder |
| `src/seven_seg.ml` (or new `src/pmod_dtx2.ml`) | 1 | 2-digit driver with rotate-180 font |
| `src/board_tang_ddr.ml`, `src/ddr3_bridge.ml` | 3 | Cached DDR3 top + vendor-protocol bridge |
| `bin/generate.ml` | 1, 3 | `tang_bram`, `tang_ddr` designs |
| `fpga/gowin.sh`, `fpga/tang.cst`, `fpga/tang.sdc` | 1 | Build/flash flow (vendor, headless) |
| `fpga/tang_ddr_top.v`, `fpga/tang_ddr.sdc` | 3 | Wrapper around vendor DDR3/PLL IP (IP referenced by path, not committed) |
| `bin/zinc.ml` | 3 | Poll `dram_ready` (fallback to `Ddr_init` for Nexys) |
| `README.md` | 1, 3 | Tang build/run instructions, UART-wedge runbook note |

Unchanged: `src/core.ml`, `src/{cache,memory,machine,uart,dram_bridge}.ml`
(`dram_bridge` stays for Nexys), `isa/`, `host/` (except the
`bin/zinc.ml` poll), `sim/`, `test/` programs, `conformance/`.

## Open questions

Resolved in phase 0: (1) bidirectional UART at 2 Mbaud works via the
BL616 bridge, with the replug-then-flash recipe for its wedge;
(2) BRAM layout = 256 BSRAM.

Still open:

1. Gowin read-before-write collision semantics for inferred SDP RAM
   (exercised implicitly by every program phase 1 runs).
2. Does the F4 key work as reset at LVCMOS15? (Not needed for
   phase 1; power-on reset is used.)
3. DDR3 capacity/addressing beyond the 68 MiB `Layout.ddr` needs —
   not required for parity; only if a future layout grows.
4. Gowin routing convergence for the full BRAM design: routing
   phase 0 ran >25 min without completing on the first attempt
   (synthesis: LUT 25,681 = 19%, DSP 16, BSRAM 256). Retrying with
   `place_option 2`/`route_option 0` and a 2 h timeout; if routing
   still stalls, options are a smaller Tang BRAM layout (fewer
   BSRAMs to broadcast to) or going straight to the cached design.
