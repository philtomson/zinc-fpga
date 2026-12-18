/* sdboot.c -- the boot ROM's SD loader (../sdboot.h) as a program for rt/load.py, so
 * it can be tried without a new bitstream. It runs from 112 MiB (sdstub.S copies
 * it there), out of the way of what it loads.
 *
 *   rt/build-sdboot.sh OUT.bin && rt/load.py OUT.bin
 */
#define main alive_main
#include "../alive.c"
#undef main

void platform_init(void) { uart_init(); }

void exit(int code)
{
    (void)code;
    back_to_rom();
}

int main(void)
{
    sd_boot();
    return 0;
}
