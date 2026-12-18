/* sdstub.S -- at address 0 (load.py): copies sdboot, linked at 112 MiB, there and
   jumps to it, so that sdboot can load a program at address 0. */
    .section .text.init
    .globl  _start
_start:
    la      t0, blob
    la      t2, blob_end
    li      t1, 0x07000000
1:  lw      t3, 0(t0)
    sw      t3, 0(t1)
    addi    t0, t0, 4
    addi    t1, t1, 4
    bltu    t0, t2, 1b
    csrw    0x7cc, 6            /* D-cache written back, whether or not it was on */
    .word   0x0000100f          /* fence.i */
    li      t1, 0x07000000
    jr      t1
    .balign 4
blob:
    .incbin "sdboot_high.bin"
    .balign 4
blob_end:
