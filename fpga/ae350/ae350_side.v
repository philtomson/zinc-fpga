// The GW5AST's hard RISC-V (the AE350) beside the ZINC machine, in the
// tang_ddr_ae350 design: its PLL, reset, boot ROM and a small slave on its
// fabric window (a counter at 0xE800_0000, 4 KB of RAM at 0xE800_1000, and at
// 0xE800_2000 a byte link to the machine's serial protocol, ae350_link.v).
// Its data memory (0x0000_0000-0x7FFF_FFFF) is the DDR3, through ddr3_share.v
// (a 128 MiB window of it, which wraps); it doesn't yet reach the machine. Adapted from the Tang Console
// demo in c_parser_hotwright (see ae350_axil.v).
module ae350_side #(
    parameter ROM = "alive.hex"           // gowin.sh makes this an absolute path
) (
    input  wire clk,                      // the board's 50 MHz
    input  wire uart_rx,
    input  wire zinc_tx,
    output wire uart_tx,
    output wire zinc_rx,                  // the machine's receiver: the pin, or the link
    // the SD card, on the AE350's SPI2 (0xF0F0_0000); chip select is bit 0 of
    // 0xE800_3000 (write only), so software can hold it across transfers
    output wire sd_clk,
    output wire sd_cs,
    output wire sd_mosi,
    input  wire sd_miso,
    // the core's data-memory port (DDR_H*), in the DDR3 controller's clock domain
    input  wire        ddr_clk,
    output wire [31:0] ddr_haddr,
    output wire [1:0]  ddr_htrans,
    output wire        ddr_hwrite,
    output wire [2:0]  ddr_hsize,
    output wire [63:0] ddr_hwdata,
    input  wire [63:0] ddr_hrdata,
    input  wire        ddr_hready,
    input  wire        ddr_hresp
);
    // The CPU's PLL must be at PLL_R[0] (ae350.cst): 800 MHz core, 50 MHz bus.
    wire ae_core_clk, ae_clk, ae_lock;
    PLL #(.FCLKIN("50"), .IDIV_SEL(1), .FBDIV_SEL(1), .MDIV_SEL(16),
          .ODIV1_SEL(1), .ODIV2_SEL(16),
          .CLKOUT0_EN("FALSE"), .CLKOUT1_EN("TRUE"), .CLKOUT2_EN("TRUE")) u_cpu_pll (
        .CLKIN(clk), .CLKFB(1'b0), .RESET(1'b0), .PLLPWD(1'b0), .RESET_I(1'b0), .RESET_O(1'b0),
        .ENCLK0(1'b0), .ENCLK1(1'b1), .ENCLK2(1'b1), .ENCLK3(1'b0), .ENCLK4(1'b0), .ENCLK5(1'b0), .ENCLK6(1'b0),
        .CLKOUT1(ae_core_clk), .CLKOUT2(ae_clk), .LOCK(ae_lock));
    reg [24:0] ae_por = 0;
    always @(posedge ae_clk) if (!ae_lock) ae_por <= 0; else if (!ae_por[24]) ae_por <= ae_por + 1'b1;
    wire ae_rstn = ae_por[24];

    wire [31:0] awaddr, wdata, araddr; wire [3:0] wstrb;
    wire awvalid, wvalid, bready, arvalid, rready;
    reg  awready = 0, wready = 0, bvalid = 0, arready = 0, rvalid = 0;
    reg  [31:0] rdata = 0, cnt = 0;
    wire        cpu_txd;
    wire spi_clk_o, spi_clk_oe, spi_mosi_o, spi_mosi_oe;
    reg  sd_cs_q = 1'b1;
    // not gated by the block's output enables: we are the only driver of these pins
    assign sd_clk  = spi_clk_o;
    assign sd_mosi = spi_mosi_o;
    assign sd_cs   = sd_cs_q;
    ae350_axil #(.INIT_FILE(ROM), .ROM_AW(10), .DDR(1)) cpu (
        .spi_miso(sd_miso), .spi_clk_i(sd_clk), .spi_clk_o(spi_clk_o), .spi_clk_oe(spi_clk_oe),
        .spi_mosi_o(spi_mosi_o), .spi_mosi_oe(spi_mosi_oe),
        .core_clk(ae_core_clk), .m_axi_aclk(ae_clk), .m_axi_aresetn(ae_rstn),
        .m_axi_awaddr(awaddr), .m_axi_awvalid(awvalid), .m_axi_awready(awready),
        .m_axi_wdata(wdata), .m_axi_wstrb(wstrb), .m_axi_wvalid(wvalid), .m_axi_wready(wready),
        .m_axi_bresp(2'b00), .m_axi_bvalid(bvalid), .m_axi_bready(bready),
        .m_axi_araddr(araddr), .m_axi_arvalid(arvalid), .m_axi_arready(arready),
        .m_axi_rdata(rdata), .m_axi_rresp(2'b00), .m_axi_rvalid(rvalid), .m_axi_rready(rready),
        .irq(16'h0), .uart1_txd(cpu_txd), .uart1_rxd(uart_rx), .cpu_wfi(),
        .ddr_clk(ddr_clk), .ddr_haddr(ddr_haddr), .ddr_htrans(ddr_htrans), .ddr_hburst(),
        .ddr_hprot(), .ddr_hwrite(ddr_hwrite), .ddr_hsize(ddr_hsize), .ddr_hwdata(ddr_hwdata),
        .ddr_hrdata(ddr_hrdata), .ddr_hready(ddr_hready), .ddr_hresp(ddr_hresp));

    // The byte link (ae350_link.v), registers at 0xE800_2000:
    //   +0  write: send a byte to the machine (when STATUS.0 is clear)
    //       read:  bit 8 set and the oldest received byte in 7:0, which it
    //              removes; 0 if none has arrived
    //   +4  read:  bit 0 sending, bit 1 a byte waiting, bit 2 overrun (a byte
    //              was dropped), bit 8 the link is selected
    //       write: bit 0 selects the link (the machine then hears the link
    //              and not the pin, and the pin carries only the AE350's
    //              UART), bit 1 clears the overrun
    wire       link_txd, link_busy, link_valid, link_overrun;
    wire [7:0] link_data;
    reg        link_send = 0, link_pop = 0, link_clr = 0, link_mode = 0;
    reg  [7:0] link_byte = 0;
    ae350_link link (.clk(ae_clk), .rxd(zinc_tx), .txd(link_txd),
        .tx_send(link_send), .tx_data(link_byte), .tx_busy(link_busy),
        .rx_valid(link_valid), .rx_data(link_data), .rx_pop(link_pop),
        .rx_overrun(link_overrun), .rx_overrun_clear(link_clr));
    // into the machine's clock domain
    reg [2:0] rx_s = 3'b111, mode_s = 3'b0;
    always @(posedge clk) begin
        rx_s   <= {rx_s[1:0], mode_s[2] ? link_txd : uart_rx};
        mode_s <= {mode_s[1:0], link_mode};
    end
    assign zinc_rx = rx_s[2];

    reg  [7:0]  ram0 [0:1023], ram1 [0:1023], ram2 [0:1023], ram3 [0:1023];
    reg  [31:0] ram_q;
    reg         rd_ram, rd_link, rd_reg;
    // the slave: bit 12 of the address picks the RAM (0xE800_1xxx) or the counter.
    // AW and W are taken together, then B; AR then R.
    // The RAM is four byte-wide arrays, written and read from separate processes,
    // so it maps to simple dual-port block RAM (the GW5AST's single-port BSRAM has
    // no read-before-write mode, which a shared read/write process infers).
    wire w_link = awaddr[13], r_link = araddr[13];
    wire w_ram = awaddr[12] && !w_link, r_ram = araddr[12] && !r_link;
    wire w_go  = awvalid && wvalid && !awready && !bvalid;
    wire r_go  = arvalid && !arready && !rvalid;
    always @(posedge ae_clk) if (w_go && w_ram) begin
        if (wstrb[0]) ram0[awaddr[11:2]] <= wdata[7:0];
        if (wstrb[1]) ram1[awaddr[11:2]] <= wdata[15:8];
        if (wstrb[2]) ram2[awaddr[11:2]] <= wdata[23:16];
        if (wstrb[3]) ram3[awaddr[11:2]] <= wdata[31:24];
    end
    always @(posedge ae_clk) if (r_go)
        ram_q <= {ram3[araddr[11:2]], ram2[araddr[11:2]], ram1[araddr[11:2]], ram0[araddr[11:2]]};
    // RVALID a clock after the RAM read: AR taken, then R with the RAM's output
    reg r_wait = 0;
    always @(posedge ae_clk) begin
        awready <= 0; wready <= 0; arready <= 0;
        link_send <= 0; link_pop <= 0; link_clr <= 0;
        if (w_go) begin
            awready <= 1; wready <= 1;
            if (w_link && awaddr[12]) begin
                if (wstrb[0]) sd_cs_q <= wdata[0];
            end else if (w_link) begin
                if (!awaddr[2]) begin link_byte <= wdata[7:0]; link_send <= 1; end
                else begin if (wstrb[0]) link_mode <= wdata[0]; link_clr <= wdata[1]; end
            end else if (!w_ram) begin
                if (wstrb[0]) cnt[7:0]   <= wdata[7:0];   if (wstrb[1]) cnt[15:8]  <= wdata[15:8];
                if (wstrb[2]) cnt[23:16] <= wdata[23:16]; if (wstrb[3]) cnt[31:24] <= wdata[31:24];
            end
            bvalid <= 1;
        end else if (bvalid && bready) bvalid <= 0;
        if (r_go && !r_wait) begin arready <= 1; rd_ram <= r_ram; rd_link <= r_link; rd_reg <= araddr[2]; r_wait <= 1; end
        else if (r_wait) begin
            rdata <= rd_link ? (rd_reg ? {23'b0, link_mode, 5'b0, link_overrun, link_valid, link_busy}
                                       : {23'b0, link_valid, link_valid ? link_data : 8'b0})
                   : rd_ram ? ram_q : cnt;
            if (rd_link && !rd_reg && link_valid) link_pop <= 1;
            rvalid <= 1; r_wait <= 0;
        end
        else if (rvalid && rready) rvalid <= 0;
    end

    // The serial pin: both transmitters idle high, so the pin is their AND and
    // whichever sends pulls it low. The AE350 sends only when asked (alive.c), so
    // it never interrupts the machine's exchange with the computer. Its line is
    // ignored until it has been seen high for a while, in case the core drives it
    // low before its UART is set up.
    reg [2:0]  tx_s = 3'b111;
    reg [15:0] tx_high = 0;
    reg        armed = 1'b0;
    always @(posedge clk) begin
        tx_s <= {tx_s[1:0], cpu_txd};
        tx_high <= tx_s[2] ? (&tx_high ? tx_high : tx_high + 1'b1) : 16'd0;
        if (&tx_high) armed <= 1'b1;
    end
    assign uart_tx = (zinc_tx | link_mode) & (cpu_txd | ~armed);
endmodule
