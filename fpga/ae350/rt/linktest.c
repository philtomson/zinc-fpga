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
    __asm__ volatile("csrci 0x7ca, 3");     /* crt0_ddr.S turned the caches on; the fabric window wants them off */
    uart_init();
}

void exit(int code)
{
    (void)code;
    while (!(UREG(LSR) & 0x40)) ;          /* transmitter empty */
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
