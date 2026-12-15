# The AE350 beside the ZINC machine

The GW5AST-138 has a hard RISC-V, the AE350. The aim is for it to do what
`zinc.exe` does on the computer, so that the board runs on its own. This is
the first step: it runs a small program while the OCaml machine works beside
it. It can't yet reach the DDR3 or talk to the machine.

    fpga/gowin.sh tang_ddr_ae350

To ask it whether it is alive, with nothing else using the serial port:

    fpga/ae350/ask.sh

It sends `AE350?` at 115200 baud (`zinc.exe` uses 2,000,000) and the AE350
answers with a line like `AE350 alive, misa 4094312d count 00000007`. The
count goes out to the FPGA's logic and back.

It needs a RISC-V gcc (`CROSS`, by default `riscv64-linux-gnu-`; no C library
is used yet).

Things that were necessary:

- The AE350's PLL at site `PLL_R[0]` (`ae350.cst`); from any other it never
  leaves reset.
- Holding its reset for about 170 ms after the PLL locks, or a reload leaves
  the old program running from its caches.
- A 50 MHz bus. At 100 MHz the path through the AE350's `HREADY` missed timing.
- Silence on the serial pin until asked. The two transmitters are ANDed, and
  the AE350 printing unasked made `zinc.exe`'s first ping fail.

Routing is marginal: place option 0 (the default) routes, 1 to 3 didn't.
