/* crt0_ddr.S -- entry of a program loaded into the DDR3 at address 0 by the
   boot ROM: stack, .bss, caches on, main. */
    .section .text.init
    .globl  _start
_start:
    la      sp, _stack_top
    la      t1, _bss_start
    la      t2, _bss_end
1:  bgeu    t1, t2, 2f
    sw      zero, 0(t1)
    addi    t1, t1, 4
    j       1b
2:  call    platform_init
    csrsi   0x7ca, 3            /* mcache_ctl: I- and D-cache on (Andes) */
    .word   0x0000100f          /* fence.i */
    li      a0, 2
    la      a1, argv
    call    main
    call    exit
3:  j       3b
    .section .rodata
arg0: .asciz "ocamlrun"
arg1: .asciz "/prog.byte"
    .section .data
    .align 2
argv: .word arg0, arg1, 0
