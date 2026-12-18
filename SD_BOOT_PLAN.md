# Loading the zinc32 image from the SD card

Goal: the board boots on its own. At power-up the 5.65 MB zinc32 image (the `zinc>` prompt and
its programs, including the 3.8 MB toplevel) gets from the SD card into DDR3 at address 0, and
the AE350 runs it. Today `load.py` does this over the 115200-baud console in about 8 minutes.

## Facts this plan rests on

Checked in the repository or on the board:

- `LOAD!` + length + bytes puts a program at DDR3 address 0 and runs it; the boot ROM is 1,024
  words (`fpga/ae350/alive.c`, `build_rom.sh`).
- `ddr3_share.v` has two masters on the one DDR3 native port: A, the machine's bridge (priority),
  and B, the AE350's AHB port (128 MiB window at 256 MiB). The AE350's data addresses 0..0x7FFF_FFFF
  go to DDR3 through B; the machine's code and data use the first 68 MiB.
- `examples/sd_ddr_load` in `tang-console-138k-notes` loads raw sectors with CMD18 (SPI mode) into
  DDR3 words 0,1,2,... and verifies them twice. Measured on this board with a 256 GB microSD card:
  25 MHz SPI = 2.91 MB/s, 32 MiB in 11.5 s, checksums equal to the PC's. Its design runs on the DDR
  user clock (100 MHz) and uses the DDR controller directly, not our arbiter.
- Routing on `tang_ddr_ae350` is marginal (place option 0 only); the 16-byte link FIFO exists
  because 64 bytes did not route (`ae350/README.md`).

Checked on 2026-12-17 (the two quick checks):

- **SD pins are free.** `sd_clk` V15, `sd_cs` W15, `sd_mosi` Y16, `sd_miso` AA15 (from the verified
  `sd_ddr_load.cst`) appear nowhere in `fpga/build-gowin/tang_ddr_ae350/all.cst`, the constraints
  `tang_ddr_ae350` is built with. They use LVCMOS33 on bank 3.3 V like the UART pins.
- **AE350 MMIO and copy speed** (board run of a throwaway C test, `mcycle` ticks; the core clock is
  800 M ticks/s, measured by timing 1,000 UART characters at 115200 baud, 69.4 M ticks):

  | operation | ticks | time |
  |---|---|---|
  | read a fabric register (`LINK_CTL`) | 192 | 240 ns |
  | read the SoC's UART status | 160 | 200 ns |
  | write a fabric register (`LEDS`) | 208 | 260 ns |
  | store a word to DDR3, sequential, caches on (4 KB, 64 KB, 1 MB) | 132, 127, 138 | ~165 ns |
  | loader loop: read a fabric register, store the word to DDR3 (64 KB, 1 MB) | 326, 326 | 408 ns per 4 bytes |

  So a 32-bit fabric register read plus a DDR3 store runs at about 9.8 MB/s, three times the 25 MHz
  SPI wire rate (3.1 MB/s). With one read per byte it is about 3.7 MB/s; with a status poll before
  every byte, about 2 MB/s. The CPU is not the bottleneck if the engine hands over words, or at
  least does not need a status read per byte. (The 1 MB loop includes the cost of each new cache
  line being written out as it fills; the final D-cache write-back at exit is not in these numbers.)

Not checked yet (each could change the choice):

- How much fabric the loader adds, and whether the design still routes with it.
- Whether the boot ROM can be made larger than 1,024 words.

## Approach 1: a fabric loader fills the DDR3, then the AE350 runs the image

A copy of the verified `sd_ddr_load` engine (SPI init, CMD18/CMD12, packing into 32-byte words,
writes to DDR) runs at power-up, with the AE350 held in reset. When it finishes, the AE350 is
released and the ROM jumps to address 0 instead of waiting for `LOAD!`.

Pros
- The SPI and DDR logic is already proven on this board, including speed (about 2 s for our image)
  and the checksums. Little new protocol code to get right.
- The AE350 boot ROM change is a few instructions (check a "loaded" flag, jump). The ROM stays
  within 1,024 words.
- Needs no OCaml, C or runtime changes; the image is the same `zinc32_*.bin` that `load.py` sends.
- Failure is visible without software: the example's status line / PMOD display codes.
- No dependence on AE350 bus speed; the load rate is the SPI wire rate.

Cons
- It needs a third path to the DDR3. Either a third master in `ddr3_share.v` (more arbitration
  logic, and the "in-order reads" rule means a loader that only writes is the easy case) or a
  time-share in which the loader owns the port before either master starts. Both are new, timing
  critical changes next to logic that already routes only marginally.
- The loader runs on the DDR user clock; our design's AE350 side crosses into that domain through
  `ddr3_share.v`. The hand-over from loader to machine and AE350 has to be right (the arbiter
  waits for `a_init_done`, which the loader would also be waiting on).
- Fixed function. A different image means rewriting the card with `dd`. Reading files, a
  filesystem or writing back to the card later needs approach 2's machinery anyway.
- Needs a way to boot without an SD card (fall back to `LOAD!`), which has to be designed so a
  missing or bad card does not hang the board.
- More fabric (LUTs, a few BRAMs for the sector buffer if used) in a design that already has
  routing trouble.

## Approach 2: the AE350 reads the card itself

A small SPI byte engine in the fabric is a bus slave on the AE350 (say at 0xE800_3000: data,
status, clock divider, chip select). C code on the AE350 does the card protocol (CMD0, CMD8,
ACMD41, CMD18 ...) and stores the bytes to DDR3 over the port it already has.

Pros
- No new DDR3 master and no change to `ddr3_share.v`. The fabric addition is a small SPI shifter
  of the same kind as `ae350_link.v`, which is easy to simulate with Verilator like the link.
- The card logic lives in C, where it is easy to change and debug on the board, and where a
  filesystem (FatFs), several images, `ls`/`run` straight from SD files, and writing results back
  all become possible. This is the route to a self-contained board, not only to a faster load.
- Sector contents can be checked in software (header magic, length, checksum) before running.
- Works with `load.py` as a fallback, since the console path is untouched.

Cons
- Code size: SD init plus multi-block reads plus a header check will not fit in the ROM's 1,024
  words alongside the existing commands. It needs a bigger ROM (unchecked whether possible) or a
  two-stage boot: a tiny ROM stage that loads a bigger SD stage, which has to come from somewhere
  (the serial `LOAD!` path, which defeats the point, or a fixed small SD read in the ROM).
- Speed depends on the engine's interface. Measured (see above): a fabric register read costs
  240 ns and a copy of 4 bytes costs 408 ns (9.8 MB/s), so the CPU can keep up with the 25 MHz
  wire (3.1 MB/s) if the engine packs bytes into words or buffers a sector. One read per byte
  gives about 3.7 MB/s, and a status poll per byte about 2 MB/s, which is below the wire rate.
  So the engine should have a sector buffer or word-wide data register, not a bare byte shifter.
- More new software on the critical path: SD init is fiddly (the example needed late MISO sampling
  and stale-stream recovery before CMD0), and it all has to be redone in C.
- The AE350 shares the DDR3 as the lower-priority master, so heavy machine traffic could slow the
  load (not an issue at boot, when the machine is idle).

## Common to both

- Card format to start with: raw sectors from LBA 0, a header of magic, length and checksum,
  then the image, written with `dd`. A FAT filesystem is a later step. Writing the card wipes it,
  so that step is the user's.
- Reuse `make_image.py --checksum` from the notes repo to check what the loader read.
- Hardware verification each time: reload the bitstream, check `AE350?`, run the same scripted
  `zinc>` / toplevel session used on the serial path.

## Recommendation (not decided)

Approach 1 reaches "boots from SD in about 2 s" soonest, because the part that is hardest to get
right (SD protocol and timing) is already proven. The risk is the DDR3 hand-over and routing.
Approach 2 is the better foundation for files and persistence but has more unknowns (ROM size,
CPU speed) and more new code. A reasonable order is 1 first, with 2 later if files are wanted.

The two quick checks are done: the pins are free, and the AE350 can copy about 9.8 MB/s from a
word-wide fabric register into DDR3, so approach 2's speed is not a reason to reject it, as long as
the engine hands over words. Both approaches now look feasible; what remains open is fabric size
and routing, and the ROM size for approach 2.

## Option 3: the AE350's own SPI2 (tested 2026-12-17: it works)

The AE350 has a hard SPI controller (`SPI2_*` on the primitive; registers at 0xF0F0_0000,
MUG1029 chapter 10). It needs `APB_CE` bit 3 and no SPI logic in the fabric. Chip select is our
own register (0xE800_3000 bit 0).

Results on the board, reading only:

- The card initialises (CMD0, CMD8 echo 0x1AA, ACMD41, CMD58 OCR 0xC0FF8000: a block-addressed card).
- Sectors 0, 100000 and 1000000 (the last two dense data) read identically 32 times out of 32 each
  at SPI clocks of 3.1, 6.25 and 12.5 MHz (CMD17, one byte per transfer).
- **25 MHz does not work** (0 of 32). The fabric loader needed late MISO sampling there; I found
  no such adjustment for the hard block.
- The SPI clock source is 25 MHz (half the bus clock): SCLK = 25 MHz / (2 x (`SCLK_DIV` + 1)),
  and `SCLK_DIV` 0xFF means 25 MHz.
- 512-byte bursts in data-merge mode (chip select high, card not involved) took 6.3 ms per 8 KB at
  12.5 MHz: 1.30 MB/s, so about **4.3 s for the 5.65 MB image**. Not yet measured with CMD18 from
  the card, nor with the store to DDR3.
- `DIRECTIO` (0x14) reads as zero; direct pin control looks absent.

What it took in the fabric: the clock and MOSI come straight from the block, **not gated by its
`*_OE` outputs**, and `SPI2_CLK_IN` is looped back from the clock. The first build, gated and with
no loopback, got no answer from the card; which of the two changes fixed it is not separated.
Two builds with extra diagnostic logic failed to route (1,203 and 1,237 unrouted nets), so there is
very little routing room left. The working bitstream meets timing (controller_clock 100.56 MHz of
100) and `hello` still runs on the machine. A copy is in
`~/opt/zinc-bitstreams/tang_ddr_ae350.spi2.fs`, with the test programs beside it.

The three sector checksums at 3.1-12.5 MHz equal those of `~/bitnet-kria-packed-lc9/card_lc9.img`,
so the reads are correct, not only repeatable. The AE350-to-machine link (`linktest`) works on
this bitstream.

**The card in the slot holds the BitNet weights** (directory `BNKVSD01` at sector 0; it looks like
`card_lc9`). No write or erase command was sent on purpose. The 25 MHz run did send CMD17 over a
link that was garbling replies (R1 values 0x02, 0x1a, 0x34 and others, probably mis-sampled MISO);
damage is very unlikely (a write also needs a data token, an erase three commands in order), but
only `tools/make_card.py verify` or the `card_load` bitstream would confirm the whole card. Do not
drive a card with data on it above 12.5 MHz. The zinc image must not go at sector 0 of this card.

For the loader: the outputs are not gated, so what MOSI does in a read-only transfer (TransMode 2)
is up to the block, and the card watches MOSI during CMD18. Use TransMode 0 writing 0xFFFFFFFF,
or first check CMD18 with TransMode 2 against CMD17 reads of the same sectors.

Still to do: a CMD18 multi-block loader into DDR3 with a header and checksum; fitting it into the
boot ROM (1,024 words) or a second stage; writing the image to a different card; the bitstream in
flash so the board starts with no PC.

## Loader over serial: works (2026-12-17)

`fpga/ae350/rt/sdboot.c` (+ `sdstub.S`, `build-sdboot.sh`; 3.5 KB, sent with `load.py`) reads a
card written from `make_sd_image.py`'s output into DDR3 at 0, checks the checksum and runs it. On
the board with a 16 GB card: 5,652,864 bytes, checksum ok, in 3,807 ms including card start-up,
at 12.5 MHz (CMD18, data merge); then `ls` and `run hello` worked from `zinc>`.

Left for a board that starts with no PC: the loader in the boot ROM (1,024 words), falling back to
`LOAD!` when there is no card, and the bitstream in flash.

## Loader in the boot ROM: works (2026-12-17)

The card code is `fpga/ae350/sdboot.h`, used by the ROM and by `rt/sdboot.c`. The ROM is 3,608 of
4,096 bytes (compiled -Os; its `DDR3?` and `SOAK?` memory tests were removed to make room). The
bitstream routes and meets timing (controller_clock 100.56 MHz of 100);
a copy is `~/opt/zinc-bitstreams/tang_ddr_ae350.sdrom.fs`. On the board:

- After loading the bitstream and sending nothing, it booted the card (3.9 s after the 2 s wait)
  to `zinc>`; `run hello` worked.
- After `quit`, the ROM answered `AE350?` and `LINK?`, did not reboot the card, and `LOAD!` worked.
- Ctrl-C during the two seconds kept it from booting the card.

With no card the ROM printed `sdboot: no card (CMD0)` and then answered `AE350?`, `LINK?` and
`LOAD!`. Not tested: a card without an image; a power-up from flash. Left: the bitstream in
flash, so the board starts with no PC.
