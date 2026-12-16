/* linktest.c -- the AE350 byte-link test (alive.c's link_test) as a program
 * loaded into the DDR3, so it can be changed without a new bitstream:
 *
 *   rt/build-linktest.sh OUT.bin && rt/load.py OUT.bin
 */
#define main alive_main
#include "../alive.c"
#undef main

void platform_init(void)
{
#ifdef DEBUG_START
    puts_("m="); puthex(CSR(0x7ca)); puts_(" l="); puthex(UREG(LSR)); puts_(" i="); puthex(UREG(0x24));
    puts_(" f="); puthex(UREG(0x28)); puts_(" c="); puthex(UREG(0x2c)); puts_(" M="); puthex(UREG(0x30));
    puts_("\n");
#endif
    uart_init();
#ifdef DEBUG_START
    puts_("u\n");
#endif
}

void exit(int code)
{
    (void)code;
    while (!(UREG(LSR) & 0x40)) ;          /* transmitter empty */
    __asm__ volatile("csrw 0x7cc, 6");      /* leave the caches empty, then off (see platform.c) */
    __asm__ volatile(".word 0x0000100f");   /* fence.i */
    __asm__ volatile("csrci 0x7ca, 3");
    ((void (*)(void))0x80000000u)();        /* back to the boot ROM */
    for (;;) ;
}

int main(void)
{
    puts_("linktest\n");
    link_test();
    link_test();
    return 0;
}
