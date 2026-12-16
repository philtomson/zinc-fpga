/* crt0_ddr.S -- entry of a program loaded into the DDR3 at address 0 by the
   boot ROM: stack, .bss, caches on, main. */
#ifdef MARKS
    /* Debugging: a letter on UART1 at each step (the ROM has set the UART up). */
    .macro  MARK c
    li      t6, 0xF0200000
9:  lw      t5, 0x34(t6)
    andi    t5, t5, 0x20
    beqz    t5, 9b
    li      t5, \c
    sw      t5, 0x20(t6)
    .endm
#else
    .macro  MARK c
    .endm
#endif
    .section .text.init
    .globl  _start
_start:
    MARK    'a'
    la      sp, _stack_top
    la      t1, _bss_start
    la      t2, _bss_end
1:  bgeu    t1, t2, 2f
    sw      zero, 0(t1)
    addi    t1, t1, 4
    j       1b
2:  MARK    'b'
    call    platform_init
    MARK    'c'
    csrsi   0x7ca, 3            /* mcache_ctl: I- and D-cache on (Andes) */
    MARK    'd'
    .word   0x0000100f          /* fence.i */
    MARK    'e'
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
