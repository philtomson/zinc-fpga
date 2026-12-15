// The two DDR3 masters and their arbiter, with the IP's port left open for
// tb.cpp's fake IP. Master A is the generated Ddr3_bridge.
module tb_top (
    input  wire         dram_clk, core_clk, rst,
    input  wire         mem_valid, mem_we,
    input  wire [31:0]  mem_addr,
    input  wire [255:0] mem_wdata,
    output wire         mem_ready, mem_rvalid,
    output wire [255:0] mem_rdata,
    input  wire [31:0]  haddr, input wire [1:0] htrans, input wire hwrite,
    input  wire [2:0]   hsize, input wire [63:0] hwdata,
    output wire [63:0]  hrdata, output wire hready,
    input  wire         calib,
    input  wire         cmd_ready, wr_data_rdy, rd_data_valid,
    input  wire [255:0] rd_data,
    output wire [2:0]   cmd, output wire cmd_en, output wire [28:0] addr,
    output wire [255:0] wr_data, output wire wr_data_en,
    output wire [31:0]  wr_data_mask,
    output wire         b_owns, init_done
);
    wire a_writing, a_reading, a_cmd_ready, a_wr_data_rdy, a_rd_data_valid;
    wire [2:0] a_cmd; wire [28:0] a_addr; wire [255:0] a_wr_data;
    wire a_cmd_en_unused, a_wr_en_unused;
    ddr3_bridge a (
        .clock(core_clk), .clear(rst), .dram_clock(dram_clk), .dram_clear(rst),
        .calib_done(calib),
        .mem_valid(mem_valid), .mem_we(mem_we), .mem_addr(mem_addr), .mem_wdata(mem_wdata),
        .cmd_ready(a_cmd_ready), .wr_data_rdy(a_wr_data_rdy),
        .rd_data_valid(a_rd_data_valid), .rd_data(rd_data),
        .mem_ready(mem_ready), .mem_rvalid(mem_rvalid), .mem_rdata(mem_rdata),
        .init_done(init_done), .cmd(a_cmd), .cmd_en(a_cmd_en_unused), .addr(a_addr),
        .wr_data(a_wr_data), .wr_data_en(a_wr_en_unused),
        .writing(a_writing), .reading(a_reading));
    wire hresp; wire [2:0] dbg;
    ddr3_share share (
        .clk(dram_clk), .rst(rst), .calib(calib),
        .a_init_done(init_done), .a_writing(a_writing), .a_reading(a_reading),
        .a_cmd(a_cmd), .a_addr(a_addr), .a_wr_data(a_wr_data),
        .a_cmd_ready(a_cmd_ready), .a_wr_data_rdy(a_wr_data_rdy),
        .a_rd_data_valid(a_rd_data_valid),
        .haddr(haddr), .htrans(htrans), .hwrite(hwrite), .hsize(hsize), .hwdata(hwdata),
        .hrdata(hrdata), .hready(hready), .hresp(hresp), .dbg_st(dbg),
        .cmd_ready(cmd_ready), .wr_data_rdy(wr_data_rdy),
        .rd_data(rd_data), .rd_data_valid(rd_data_valid),
        .cmd(cmd), .cmd_en(cmd_en), .addr(addr), .wr_data(wr_data),
        .wr_data_en(wr_data_en), .wr_data_mask(wr_data_mask), .b_owns(b_owns));
endmodule
