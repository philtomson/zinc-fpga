// Copied from c_parser_hotwright (Hotwright/hotc), commit 3a769d70,
// blocks/processors/gowin-ae350/ae350_axil.v. Below this note it is unchanged;
// the other files its comments name are in that repository.
//
// ae350_axil -- the Gowin GW5AST's hard RISC-V (the AE350_SOC: an Andes A25,
// RV32IMAFDC) as a block. Its fabric AHB slave port is brought out as an
// AXI4-Lite master, and its boot ROM lives here in block RAM, so the CPU runs
// with nothing else on the board. GW5AST only (the Tang Mega 138K and Tang
// Console 138K); the AE350_SOC cell exists nowhere else.
//
// WHAT THE CPU SEES (Gowin MUG1031 Table 3-2, MUG1029 Table 3-1):
//   0x8000_0000  reset vector: this block's ROM, INIT_FILE, 2**ROM_AW words
//   0xA000_0000  ILM, 64 KB, inside the hard core
//   0xA020_0000  DLM, 64 KB, inside the hard core -- put the stack here
//   0xE800_0000 - 0xEFFF_FFFF  the fabric window: a load or store here becomes
//                one AXI transaction out of m_axi_, carrying the full 32-bit
//                address; the slave decodes the low bits it cares about
//   0x0000_0000 - 0x7FFF_FFFF  data memory (DDR3 on Gowin's reference design):
//                DDR = 0: not fitted -- reads return 0, writes are dropped;
//                DDR = 1: the core's own 64-bit AHB-Lite port DDR_H*, out on
//                ddr_h* in the ddr_clk domain, the AE350 the master.
//                ae350_ddr3_ahb.v puts Gowin's DDR3 controller behind it
//                (tang_console_138k_ddr3/)
//
// WHY A BRIDGE. The window is a 32-bit AHB-Lite port (EXTS_*): pipelined, with
// the write data a cycle behind its address and the slave stalling the master
// through HREADY. Each AHB transfer -- single or one beat of a burst -- becomes
// one AXI4-Lite transaction, the data phase held (HREADY low) until the AXI
// response arrives. HSIZE and the low address bits become WSTRB. An AXI
// SLVERR/DECERR becomes AHB's two-cycle ERROR response, which reaches software
// as a bus fault.
//
// THE ROM PORT (ROM_*) has no HSEL, HSIZE or HBURST: word reads only, every
// transfer valid when HTRANS[1] is set. It is answered with zero wait states,
// the block RAM read registered in the address phase.
//
// CLOCKS. m_axi_aclk is the fabric bus clock: the AHB, APB, DDR-port and RTC
// clocks, and the clock of everything on m_axi_ and of the ROM. core_clk is the
// CPU's own, and MUST come from the PLL at site PLL_R[0] (INS_LOC in the .cst):
// clocked from a pin, or from a PLL placed anywhere else, the AE350 never leaves
// reset. tang_console_138k/ runs the core at 800 MHz and the bus at 100 MHz,
// both from that PLL. The core starts 1-5 s after an SRAM load.
//
// THE TIE-OFFS (scan, SRAM margin and retention, memory BIST JTAG, test, SPI2,
// I2C, DMA) are LiteX's (litex/soc/cores/cpu/gowin_ae350/core.py), the one
// open-source design that drives the bare cell. Its debug JTAG is not brought out.
// (Since the copy: SPI2 is brought out and its clock enabled, for the SD card.)
`timescale 1ns / 1ps

module ae350_axil #(
    parameter INIT_FILE = "",                 // $readmemh boot image; "" = a spin loop
    parameter ROM_AW    = 10,                 // ROM words = 2**ROM_AW (default 4 KB)
    parameter DDR       = 0                   // 1: data memory on ddr_h*; 0: not fitted
) (
    input  wire        core_clk,              // the CPU's clock
    input  wire        m_axi_aclk,            // fabric bus clock (AHB/APB/ROM/m_axi_)
    input  wire        m_axi_aresetn,         // resets the CPU (HW_RSTN) and the bridge

    // AXI4-Lite master, out to the design's slaves (the 0xE800_0000 window)
    output wire [31:0] m_axi_awaddr,
    output wire        m_axi_awvalid,
    input  wire        m_axi_awready,
    output wire [31:0] m_axi_wdata,
    output wire [3:0]  m_axi_wstrb,
    output wire        m_axi_wvalid,
    input  wire        m_axi_wready,
    input  wire [1:0]  m_axi_bresp,
    input  wire        m_axi_bvalid,
    output wire        m_axi_bready,
    output wire [31:0] m_axi_araddr,
    output wire        m_axi_arvalid,
    input  wire        m_axi_arready,
    input  wire [31:0] m_axi_rdata,
    input  wire [1:0]  m_axi_rresp,
    input  wire        m_axi_rvalid,
    output wire        m_axi_rready,

    input  wire [15:0] irq,                   // GP_INT: user sources of the core's PLIC
    output wire        uart1_txd,             // the core's own UART1
    input  wire        spi_miso,              // SPI2 (chip select is the design's)
    input  wire        spi_clk_i,             // the clock as it is on the pin
    output wire        spi_clk_o, spi_clk_oe, spi_mosi_o, spi_mosi_oe,
    input  wire        uart1_rxd,
    output wire        cpu_wfi,               // high while the core sleeps in WFI

    // the data-memory port, 0x0000_0000-0x7FFF_FFFF (DDR = 1; ignored when 0):
    // 64-bit AHB-Lite, the AE350 the master, clocked by ddr_clk
    input  wire        ddr_clk,
    output wire [31:0] ddr_haddr,
    output wire [1:0]  ddr_htrans,
    output wire        ddr_hwrite,
    output wire [2:0]  ddr_hsize,
    output wire [2:0]  ddr_hburst,
    output wire [3:0]  ddr_hprot,
    output wire [63:0] ddr_hwdata,
    input  wire [63:0] ddr_hrdata,
    input  wire        ddr_hready,
    input  wire        ddr_hresp
);

    // ---- the boot ROM (ROM_* port, 0x8000_0000) ------------------------------
    wire [31:0] rom_haddr;
    wire [1:0]  rom_htrans;
    reg  [31:0] rom_hrdata;
    // An image, or no memory at all: with INIT_FILE empty every read is j .
    // (the core spins at the reset vector). No fill loop: yosys unrolls one
    // into 2**ROM_AW writes, and applies a $readmemh before an initial block's
    // assignments whatever their order, so a fill would also wipe the image. An
    // image shorter than the ROM leaves the rest undefined -- `make boot`/`make
    // hello` and ops/elf2rom.py pad theirs with j .
    generate if (INIT_FILE != "") begin : g_rom
        reg [31:0] rom [0:(1 << ROM_AW) - 1];
        initial $readmemh(INIT_FILE, rom);
        always @(posedge m_axi_aclk)
            if (rom_htrans[1]) rom_hrdata <= rom[rom_haddr[ROM_AW + 1:2]];
    end else begin : g_spin
        always @(posedge m_axi_aclk)
            if (rom_htrans[1]) rom_hrdata <= 32'h0000_006f;   // j .
    end endgenerate

    // ---- the fabric window: EXTS AHB-Lite slave -> AXI4-Lite master ----------
    wire [31:0] hs_haddr, hs_hwdata;
    wire [2:0]  hs_hsize;
    wire [1:0]  hs_htrans;
    wire        hs_hsel, hs_hwrite;
    reg         hs_hready, hs_hresp;
    reg  [31:0] hs_hrdata;

    localparam S_IDLE = 3'd0,                 // HREADY high, no data phase pending
               S_WDAT = 3'd1,                 // write data phase: HWDATA is valid now
               S_WR   = 3'd2,                 // AW/W out, waiting on B
               S_RD   = 3'd3,                 // AR out, waiting on R
               S_ERR1 = 3'd4,                 // ERROR, first cycle (HREADY low)
               S_ERR2 = 3'd5;                 // ERROR, second cycle (HREADY high)
    reg [2:0]  st;
    reg [31:0] addr_q, wdata_q;
    reg [3:0]  strb_q;
    reg        awvalid_q, wvalid_q, arvalid_q;

    function [3:0] strb_of(input [2:0] size, input [1:0] a);
        case (size)
            3'd0:    strb_of = 4'b0001 << a;
            3'd1:    strb_of = a[1] ? 4'b1100 : 4'b0011;
            default: strb_of = 4'b1111;
        endcase
    endfunction

    // An address phase completes on any clock HREADY is high: in S_IDLE, and in
    // the second cycle of an ERROR response, which ends the previous data phase.
    wire accept = hs_hready && hs_hsel && hs_htrans[1];

    always @(posedge m_axi_aclk) begin
        if (!m_axi_aresetn) begin
            st <= S_IDLE; hs_hready <= 1'b1; hs_hresp <= 1'b0;
            awvalid_q <= 1'b0; wvalid_q <= 1'b0; arvalid_q <= 1'b0;
        end else case (st)
            S_IDLE, S_ERR2: begin
                hs_hresp <= 1'b0;
                if (accept) begin
                    addr_q    <= hs_haddr;
                    strb_q    <= strb_of(hs_hsize, hs_haddr[1:0]);
                    hs_hready <= 1'b0;
                    if (hs_hwrite) st <= S_WDAT;
                    else begin arvalid_q <= 1'b1; st <= S_RD; end
                end else st <= S_IDLE;
            end
            S_WDAT: begin
                wdata_q <= hs_hwdata; awvalid_q <= 1'b1; wvalid_q <= 1'b1; st <= S_WR;
            end
            S_WR: begin
                if (m_axi_awready) awvalid_q <= 1'b0;
                if (m_axi_wready)  wvalid_q  <= 1'b0;
                if (m_axi_bvalid && m_axi_bready) begin
                    if (m_axi_bresp[1]) begin hs_hresp <= 1'b1; st <= S_ERR1; end
                    else begin hs_hready <= 1'b1; st <= S_IDLE; end
                end
            end
            S_RD: begin
                if (m_axi_arready) arvalid_q <= 1'b0;
                if (m_axi_rvalid && m_axi_rready) begin
                    hs_hrdata <= m_axi_rdata;
                    if (m_axi_rresp[1]) begin hs_hresp <= 1'b1; st <= S_ERR1; end
                    else begin hs_hready <= 1'b1; st <= S_IDLE; end
                end
            end
            S_ERR1:  begin hs_hready <= 1'b1; st <= S_ERR2; end
            default: begin st <= S_IDLE; hs_hready <= 1'b1; hs_hresp <= 1'b0; end
        endcase
    end

    assign m_axi_awaddr  = addr_q;
    assign m_axi_awvalid = awvalid_q;
    assign m_axi_wdata   = wdata_q;
    assign m_axi_wstrb   = strb_q;
    assign m_axi_wvalid  = wvalid_q;
    assign m_axi_bready  = (st == S_WR) && !awvalid_q && !wvalid_q;
    assign m_axi_araddr  = addr_q;
    assign m_axi_arvalid = arvalid_q;
    assign m_axi_rready  = (st == S_RD) && !arvalid_q;

    // ---- the hard core -------------------------------------------------------
    AE350_SOC soc (
        // clocks, enables, reset
        .POR_N(1'b1), .HW_RSTN(m_axi_aresetn),
        .CORE_CLK(core_clk), .DDR_CLK(DDR ? ddr_clk : m_axi_aclk), .AHB_CLK(m_axi_aclk),
        .APB_CLK(m_axi_aclk), .RTC_CLK(m_axi_aclk),
        .CORE_CE(1'b1), .AXI_CE(1'b1), .DDR_CE(1'b1), .AHB_CE(1'b1),
        .APB_CE(8'b0000_1011),                  // the APB bus, UART1 and SPI
        .APB2AHB_CE(1'b1),
        .PRESETN(), .HRESETN(), .DDR_RSTN(),
        .CORE0_WFI_MODE(cpu_wfi), .WAKEUP_IN(1'b0), .RTC_WAKEUP(),
        .GP_INT(irq), .DMA_REQ(8'h00), .DMA_ACK(),

        // boot ROM
        .ROM_HADDR(rom_haddr), .ROM_HTRANS(rom_htrans), .ROM_HWRITE(),
        .ROM_HRDATA(rom_hrdata), .ROM_HREADY(1'b1), .ROM_HRESP(1'b0),

        // the fabric window
        .EXTS_HADDR(hs_haddr), .EXTS_HTRANS(hs_htrans), .EXTS_HWRITE(hs_hwrite),
        .EXTS_HSIZE(hs_hsize), .EXTS_HBURST(), .EXTS_HPROT(), .EXTS_HSEL(hs_hsel),
        .EXTS_HWDATA(hs_hwdata), .EXTS_HRDATA(hs_hrdata),
        .EXTS_HREADYIN(hs_hready), .EXTS_HRESP(hs_hresp),

        // extended APB slave: not used (the window above is the way out)
        .APB_PADDR(), .APB_PENABLE(), .APB_PSEL(), .APB_PWDATA(), .APB_PWRITE(),
        .APB_PPROT(), .APB_PSTRB(),
        .APB_PRDATA(32'h0), .APB_PREADY(1'b1), .APB_PSLVERR(1'b0),

        // data memory (0x0000_0000): ddr_h* when DDR = 1, else not fitted --
        // reads 0, writes dropped
        .DDR_HADDR(ddr_haddr), .DDR_HBURST(ddr_hburst), .DDR_HPROT(ddr_hprot), .DDR_HSIZE(ddr_hsize),
        .DDR_HTRANS(ddr_htrans), .DDR_HWDATA(ddr_hwdata), .DDR_HWRITE(ddr_hwrite),
        .DDR_HRDATA(DDR ? ddr_hrdata : 64'h0), .DDR_HREADY(DDR ? ddr_hready : 1'b1),
        .DDR_HRESP(DDR ? ddr_hresp : 1'b0),

        // fabric-as-master into ILM/DLM: idle
        .EXTM_HADDR(32'h0), .EXTM_HBURST(3'b0), .EXTM_HPROT(4'b0), .EXTM_HSEL(1'b0),
        .EXTM_HSIZE(3'b0), .EXTM_HTRANS(2'b0), .EXTM_HWDATA(64'h0), .EXTM_HWRITE(1'b0),
        .EXTM_HREADY(1'b0), .EXTM_HRDATA(), .EXTM_HREADYOUT(), .EXTM_HRESP(),

        // UART1 out; UART2, GPIO, PWM, SPI2, I2C quiet
        .UART1_TXD(uart1_txd), .UART1_RXD(uart1_rxd), .UART1_RTSN(), .UART1_DTRN(),
        .UART1_OUT1N(), .UART1_OUT2N(),
        .UART1_CTSN(1'b0), .UART1_DSRN(1'b0), .UART1_DCDN(1'b0), .UART1_RIN(1'b0),
        .UART2_TXD(), .UART2_RTSN(), .UART2_DTRN(), .UART2_OUT1N(), .UART2_OUT2N(),
        .UART2_RXD(1'b0), .UART2_CTSN(1'b1), .UART2_DCDN(1'b1), .UART2_DSRN(1'b1),
        .UART2_RIN(1'b1),
        .GPIO_IN(32'h0), .GPIO_OUT(), .GPIO_OE(),
        .CH0_PWM(), .CH0_PWMOE(), .CH1_PWM(), .CH1_PWMOE(),
        .CH2_PWM(), .CH2_PWMOE(), .CH3_PWM(), .CH3_PWMOE(),
        .SPI2_HOLDN_IN(1'b0), .SPI2_WPN_IN(1'b0), .SPI2_CLK_IN(spi_clk_i),
        .SPI2_CSN_IN(1'b1), .SPI2_MISO_IN(spi_miso), .SPI2_MOSI_IN(1'b0),
        .SPI2_HOLDN_OUT(), .SPI2_HOLDN_OE(), .SPI2_WPN_OUT(), .SPI2_WPN_OE(),
        .SPI2_CLK_OUT(spi_clk_o), .SPI2_CLK_OE(spi_clk_oe), .SPI2_CSN_OUT(), .SPI2_CSN_OE(),
        .SPI2_MISO_OUT(), .SPI2_MISO_OE(), .SPI2_MOSI_OUT(spi_mosi_o), .SPI2_MOSI_OE(spi_mosi_oe),
        .I2C_SCL_IN(1'b0), .I2C_SDA_IN(1'b0), .I2C_SCL(), .I2C_SDA(),

        // debug JTAG off
        .DBG_TCK(1'b1), .TMS_IN(1'b1), .TRST_IN(1'b1), .TDI_IN(1'b0),
        .TDO_OUT(), .TDO_OE(),

        // scan, test, memory BIST, SRAM margin/retention: LiteX's values
        .SCAN_TEST(1'b0), .SCAN_EN(1'b0), .SCAN_IN(20'hfffff), .SCAN_OUT(),
        .TEST_CLK(1'b0), .TEST_MODE(1'b0), .TEST_RSTN(1'b1),
        .INTEG_TCK(1'b1), .INTEG_TDI(1'b1), .INTEG_TMS(1'b1), .INTEG_TRST(1'b0),
        .INTEG_TDO(),
        .PGEN_CHAIN_I(1'b1), .PRDYN_CHAIN_O(),
        .EMA(3'b011), .EMAW(2'b01), .EMAS(1'b0), .RET1N(1'b1), .RET2N(1'b1)
    );
endmodule
