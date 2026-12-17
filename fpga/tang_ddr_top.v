// The ZINC core with DDR3 on the Tang Retro Console 138K: the Hardcaml
// design (src/board_tang_ddr.ml, module zinc_tang_ddr) next to Gowin's
// DDR3 Memory Interface IP and PLL, which own the DDR3 pins. Clocking
// and reset follow the verified settings in tang-console-138k-notes
// doc 03 / examples/ddr3_selftest: the memory-clock enable follows the
// IP's pll_stop, the PLL is never reset, and the controller reset is
// released a few cycles after pll_lock.
//
// The DDR IP files (ddr3_memory_interface/, gowin_pll/) are generated
// vendor IP and are not in this repo; fpga/gowin.sh takes their path
// from $TANG_DDR_IP (default ../bitnet-kv260/hardware/tang/board/ip).
module top (
    input  wire        clk,          // 50 MHz, V22
    input  wire        uart_rx,      // V14
    output wire        uart_tx,      // U15
    output wire        led_V13,      // V13
`ifdef ZINC_AE350
    output wire        sd_clk,       // the SD card, on the AE350's SPI2
    output wire        sd_cs,
    output wire        sd_mosi,
    input  wire        sd_miso,
`endif
    input  wire        key1_F4,      // F4 (unused; named for the .cst)
    output wire [6:0]  pmod_seg,     // PMOD-DTx2 in PMOD0
    output wire        pmod_sel,
    output wire [14:0] ddr_addr,
    output wire [2:0]  ddr_bank,
    output wire        ddr_cs,
    output wire        ddr_ras,
    output wire        ddr_cas,
    output wire        ddr_we,
    output wire        ddr_ck,
    output wire        ddr_ck_n,
    output wire        ddr_cke,
    output wire        ddr_odt,
    output wire        ddr_reset_n,
    output wire [3:0]  ddr_dm,
    inout  wire [31:0] ddr_dq,
    inout  wire [3:0]  ddr_dqs,
    inout  wire [3:0]  ddr_dqs_n
);
    // ---- clocks and resets (as in the verified self-test) ----
    wire pll_lock, pll_stop, memory_clk;
    wire clk_x1;                     // 100 MHz user clock from the IP
    reg  [7:0] rst_shift = 8'd0;     // controller reset: 8 clk after pll_lock
    always @(posedge clk or negedge pll_lock)
        if (!pll_lock) rst_shift <= 8'd0;
        else           rst_shift <= {rst_shift[6:0], 1'b1};
    wire ctl_rst_n = rst_shift[7];

    // Memory-clock enable FOLLOWS pll_stop (holding it at 1 made
    // calibration drop repeatedly); the OR keeps the clock running
    // while the controller is in reset.
    wire mem_clk_en = !ctl_rst_n || pll_stop;

    Gowin_PLL Gowin_PLL_inst (
        .lock(pll_lock), .clkout0(), .clkout1(), .clkout2(memory_clk),
        .clkin(clk), .init_clk(clk), .reset(1'b0),      // never reset the PLL
        .enclk0(1'b1), .enclk1(1'b1), .enclk2(mem_clk_en)
    );

    // User-domain reset.
    reg [2:0] urst = 3'd0;
    always @(posedge clk_x1 or negedge ctl_rst_n)
        if (!ctl_rst_n) urst <= 3'd0;
        else            urst <= {urst[1:0], 1'b1};
    wire urst_n = urst[2];

    // ---- ZINC core (Hardcaml) ----
    wire        zinc_tx;
    wire        led;
    wire [6:0]  seg;
    wire        sel;
    wire [2:0]  cmd;
    wire        cmd_en, wr_data_en;
    wire        ddr_writing, ddr_reading;
    wire [28:0] addr;
    wire [255:0] wr_data;
    wire        cmd_ready, wr_data_rdy, rd_data_valid;
    wire [255:0] rd_data;
    wire        calib_raw;
    wire        zinc_rx;     // the machine's receiver: the serial pin, or the AE350's link

`ifdef ZINC_AE350
    // The OCaml machine and the AE350 share the DDR3 port (fpga/ae350/ddr3_share.v):
    // the machine's handshake comes through the arbiter.
    wire        z_cmd_ready, z_wr_data_rdy, z_rd_data_valid, z_init_done;
    wire [2:0]  z_cmd;
    wire [28:0] z_addr;
    wire [255:0] z_wr_data;
    wire        wr_data_en_unused;
    zinc_tang_ddr zinc (
        .clk(clk),
        .uart_rx(zinc_rx),
        .uart_tx(zinc_tx),
        .led(led),
        .pmod_seg(seg),
        .pmod_sel(sel),
        .dram_clock(clk_x1),
        .dram_clear(~urst_n),
        .calib_done(calib_raw),
        .dram_cmd_ready(z_cmd_ready),
        .dram_wr_data_rdy(z_wr_data_rdy),
        .dram_rd_data_valid(z_rd_data_valid),
        .dram_rd_data(rd_data),
        .cmd(z_cmd),
        .ddr_writing(ddr_writing),
        .ddr_reading(ddr_reading),
        .addr(z_addr),
        .wr_data(z_wr_data),
        .init_done(z_init_done)
    );
    wire [31:0] ddr_mask;
    wire [31:0] dh_addr, dh_hwdata_unused; wire [1:0] dh_trans; wire dh_write; wire [2:0] dh_size;
    wire [63:0] dh_wdata, dh_rdata; wire dh_ready, dh_resp; wire [2:0] dh_st; wire b_owns;
    ddr3_share share (
        .clk(clk_x1), .rst(~urst_n), .calib(calib_raw),
        .a_init_done(z_init_done), .a_writing(ddr_writing), .a_reading(ddr_reading),
        .a_cmd(z_cmd), .a_addr(z_addr), .a_wr_data(z_wr_data),
        .a_cmd_ready(z_cmd_ready), .a_wr_data_rdy(z_wr_data_rdy),
        .a_rd_data_valid(z_rd_data_valid),
        .haddr(dh_addr), .htrans(dh_trans), .hwrite(dh_write), .hsize(dh_size),
        .hwdata(dh_wdata), .hrdata(dh_rdata), .hready(dh_ready), .hresp(dh_resp),
        .dbg_st(dh_st),
        .cmd_ready(cmd_ready), .wr_data_rdy(wr_data_rdy),
        .rd_data(rd_data), .rd_data_valid(rd_data_valid),
        .cmd(cmd), .cmd_en(cmd_en), .addr(addr), .wr_data(wr_data),
        .wr_data_en(wr_data_en), .wr_data_mask(ddr_mask), .b_owns(b_owns));
`else
    zinc_tang_ddr zinc (
        .clk(clk),
        .uart_rx(uart_rx),
        .uart_tx(zinc_tx),
        .led(led),
        .pmod_seg(seg),
        .pmod_sel(sel),
        .dram_clock(clk_x1),
        .dram_clear(~urst_n),
        .calib_done(calib_raw),
        .dram_cmd_ready(cmd_ready),
        .dram_wr_data_rdy(wr_data_rdy),
        .dram_rd_data_valid(rd_data_valid),
        .dram_rd_data(rd_data),
        .cmd(cmd),
        .ddr_writing(ddr_writing),
        .ddr_reading(ddr_reading),
        .addr(addr),
        .wr_data(wr_data),
        .init_done()
    );

    // The controller's copy of the bridge's handshake (Ddr3_bridge):
    //   wr_data_en = writing & cmd_ready & wr_data_rdy
    //   cmd_en     = wr_data_en | reading
    // Its own two LUTs, so that they can sit beside the controller's
    // flip-flops (tang_ddr.cst) while the bridge's state machine keeps
    // its own copy close by. Shared, one of the two is 70 rows away.
    LUT4 #(.INIT(16'hFF80)) ddr_cmd_en_lut (
        .I0(ddr_writing), .I1(cmd_ready), .I2(wr_data_rdy), .I3(ddr_reading),
        .F(cmd_en));
    LUT3 #(.INIT(8'h80)) ddr_wr_data_en_lut (
        .I0(ddr_writing), .I1(cmd_ready), .I2(wr_data_rdy),
        .F(wr_data_en));
    wire [31:0] ddr_mask = 32'd0;
`endif
    assign led_V13 = led;
    assign pmod_seg = seg;
    assign pmod_sel = sel;
`ifdef ZINC_AE350
    // The hard RISC-V, which shares the serial pin (fpga/ae350).
    ae350_side side (.clk(clk), .uart_rx(uart_rx), .zinc_rx(zinc_rx),
                     .zinc_tx(zinc_tx), .uart_tx(uart_tx),
                     .sd_clk(sd_clk), .sd_cs(sd_cs), .sd_mosi(sd_mosi), .sd_miso(sd_miso),
                     .ddr_clk(clk_x1), .ddr_haddr(dh_addr), .ddr_htrans(dh_trans),
                     .ddr_hwrite(dh_write), .ddr_hsize(dh_size), .ddr_hwdata(dh_wdata),
                     .ddr_hrdata(dh_rdata), .ddr_hready(dh_ready), .ddr_hresp(dh_resp));
`else
    assign uart_tx = zinc_tx;
`endif
    wire unused_key = key1_F4;

    // ---- DDR3 controller ----
    DDR3_Memory_Interface_Top u_ddr3 (
        .memory_clk(memory_clk), .pll_stop(pll_stop), .clk(clk),
        .rst_n(ctl_rst_n), .clk_out(clk_x1), .pll_lock(pll_lock),
        .ddr_rst(), .init_calib_complete(calib_raw),
        .cmd_ready(cmd_ready), .cmd(cmd),
        .cmd_en(cmd_en), .addr(addr),
        .wr_data_rdy(wr_data_rdy), .wr_data(wr_data), .wr_data_en(wr_data_en),
        .wr_data_end(1'b1), .wr_data_mask(ddr_mask),
        .rd_data(rd_data), .rd_data_valid(rd_data_valid), .rd_data_end(),
        .sr_req(1'b0), .ref_req(1'b0), .sr_ack(), .ref_ack(), .burst(1'b0),
        .O_ddr_addr(ddr_addr), .O_ddr_ba(ddr_bank), .O_ddr_cs_n(ddr_cs),
        .O_ddr_ras_n(ddr_ras), .O_ddr_cas_n(ddr_cas), .O_ddr_we_n(ddr_we),
        .O_ddr_clk(ddr_ck), .O_ddr_clk_n(ddr_ck_n), .O_ddr_cke(ddr_cke),
        .O_ddr_odt(ddr_odt), .O_ddr_reset_n(ddr_reset_n), .O_ddr_dqm(ddr_dm),
        .IO_ddr_dq(ddr_dq), .IO_ddr_dqs(ddr_dqs), .IO_ddr_dqs_n(ddr_dqs_n)
    );
endmodule
