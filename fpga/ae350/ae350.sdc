// The AE350's bus clock, unrelated to the machine's clocks.
create_clock -name ae_bus -period 20.000 [get_pins {side/u_cpu_pll/CLKOUT2}]
set_clock_groups -asynchronous -group [get_clocks {ae_bus}] -group [get_clocks {memory_clock controller_clock sys_clk}]
