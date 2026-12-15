/* A program for the DDR3 window (128 MiB at address 0, which wraps): code, data,
   bss and heap upward, the stack down from the top. */
OUTPUT_ARCH(riscv)
ENTRY(_start)
MEMORY { DDR (rwx) : ORIGIN = 0x00000000, LENGTH = 128M }
SECTIONS {
    .text : { *(.text.init) *(.text .text.*) } > DDR
    .rodata : { *(.rodata .rodata.*) *(.srodata .srodata.*) } > DDR
    .data : { *(.data .data.*) *(.sdata .sdata.*) *(.tdata .tdata.*) . = ALIGN(16); } > DDR
    .progdata : { prog_start = .; KEEP(*(.progdata)) prog_end = .; . = ALIGN(16); } > DDR
    .bss : { _bss_start = .; *(.bss .bss.* ) *(.sbss .sbss.*) *(COMMON) . = ALIGN(16); _bss_end = .; } > DDR
    _end = .;
    _stack_top = ORIGIN(DDR) + LENGTH(DDR) - 16;
    _heap_limit = _stack_top - 1M;
    /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.eh_frame*) }
}
