/* link.ld -- alive.c on ae350_axil: code and constants in the block's ROM at the
   reset vector, everything writable in the demo's fabric RAM through the window. */
OUTPUT_ARCH(riscv)
ENTRY(_start)
MEMORY {
    ROM (rx)  : ORIGIN = 0x80000000, LENGTH = 4K    /* ae350_axil ROM, ROM_AW = 10 */
    RAM (rw)  : ORIGIN = 0xE8001000, LENGTH = 4K - 4    /* ae350_side.v; the last word is alive.c's */
}
SECTIONS {
    .text : { *(.text.init) *(.text .text.*) *(.rodata .rodata.*) *(.srodata .srodata.*) . = ALIGN(4); } > ROM
    .data : { _data_start = .; *(.data .data.*) *(.sdata .sdata.*) . = ALIGN(4); _data_end = .; } > RAM AT > ROM
    _data_load = LOADADDR(.data);
    .bss  : { _bss_start = .; *(.bss .bss.*) *(.sbss .sbss.*) *(COMMON) . = ALIGN(4); _bss_end = .; } > RAM
    _stack_top = ORIGIN(RAM) + LENGTH(RAM);
    /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.note*) *(.eh_frame*) }
}
