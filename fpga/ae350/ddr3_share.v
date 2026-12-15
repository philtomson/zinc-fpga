// ddr3_share -- the OCaml machine's DDR3 bridge (Ddr3_bridge, master A) and
// the AE350's AHB port (ae350_ddr3_ahb, master B) on the one DDR3 native
// port, in the IP's user-clock domain.
//
// HOW. Whoever holds the grant sees the IP's cmd_ready and wr_data_rdy; the
// other sees them low, so the other waits exactly as it would for a busy IP.
// A command is taken in a single cycle (a write's data goes with it), so
// the grant can change between commands. It cannot change while a read is
// outstanding: the IP returns reads in order, with nothing to say whose
// they are, so the grant stays until the data has come back.
//
// A has priority: it is the machine, whose host-visible timing we keep.
// The grant moves to A as soon as A has a command waiting and no read is
// outstanding, and to B only while A has nothing waiting.
//
// MEMORY. A's addresses are used as they are (the machine's code and data
// are in the first 68 MiB). B's are [B_BASE_WORDS] plus the AHB address,
// which wraps at 2**B_ADDR_BITS bytes: by default a 128 MiB window at
// 256 MiB. The two never touch each other's memory.
//
// B starts once A's bridge has calibrated and verified the memory
// ([a_init_done] has been seen), so the two never fight during start-up.
//
// A lost response would hold the grant forever, so [rd_out] clears itself
// after 4096 cycles (A's own read timeout is 1024, its second 2048).
`timescale 1ns / 1ps

module ddr3_share #(
    parameter B_ADDR_BITS   = 27,
    parameter B_READ_BUFFER = 0,              // see ae350_ddr3_ahb
    parameter [28:0] B_BASE_WORDS = 29'h0400_0000     // byte 256 MiB, in 32-bit words
) (
    input  wire         clk,                  // the IP's clk_out
    input  wire         rst,                  // synchronous, active high
    input  wire         calib,                // init_calib_complete

    // master A: Ddr3_bridge's outputs and the three IP inputs it takes
    input  wire         a_init_done,
    input  wire         a_writing,
    input  wire         a_reading,
    input  wire [2:0]   a_cmd,
    input  wire [28:0]  a_addr,
    input  wire [255:0] a_wr_data,
    output wire         a_cmd_ready,
    output wire         a_wr_data_rdy,
    output wire         a_rd_data_valid,

    // master B: the AE350's DDR_H* port
    input  wire [31:0]  haddr,
    input  wire [1:0]   htrans,
    input  wire         hwrite,
    input  wire [2:0]   hsize,
    input  wire [63:0]  hwdata,
    output wire [63:0]  hrdata,
    output wire         hready,
    output wire         hresp,
    output wire [2:0]   dbg_st,

    // the Gowin DDR3 native port
    input  wire         cmd_ready,
    input  wire         wr_data_rdy,
    input  wire [255:0] rd_data,
    input  wire         rd_data_valid,
    output wire [2:0]   cmd,
    output wire         cmd_en,
    output wire [28:0]  addr,
    output wire [255:0] wr_data,
    output wire         wr_data_en,
    output wire [31:0]  wr_data_mask,

    output wire         b_owns                // the grant, for a bring-up trace
);
    // ---- the grant ----
    reg  gb;                                  // 1: B holds the grant
    reg  rd_out;                              // a read has been accepted and not answered
    reg  [11:0] rd_age;
    reg  b_go;                                // A's bridge has verified the memory

    wire b_req_raw;
    wire a_req = a_writing | a_reading;
    wire b_req = b_req_raw & b_go;

    // ---- A ----
    wire a_rdy  = cmd_ready & ~gb;
    wire a_wrdy = wr_data_rdy & ~gb;
    wire a_wr_en = a_writing & a_rdy & a_wrdy;
    wire a_en    = a_wr_en | (a_reading & a_rdy);
    assign a_cmd_ready     = a_rdy;
    assign a_wr_data_rdy   = a_wrdy;
    assign a_rd_data_valid = rd_data_valid & ~gb;

    // ---- B ----
    wire [2:0]   b_cmd;
    wire         b_en, b_wr_en;
    wire [28:0]  b_addr;
    wire [255:0] b_wr_data;
    wire [31:0]  b_mask;
    wire         b_end_unused;
    ae350_ddr3_ahb #(.ADDR_BITS(B_ADDR_BITS), .READ_BUFFER(B_READ_BUFFER)) ahb (
        .clk(clk), .rstn(~rst), .calib(b_go),
        .haddr(haddr), .htrans(htrans), .hwrite(hwrite), .hsize(hsize),
        .hwdata(hwdata), .hrdata(hrdata), .hready(hready), .hresp(hresp),
        .dbg_st(dbg_st), .req(b_req_raw),
        .cmd_ready(cmd_ready & gb), .cmd(b_cmd), .cmd_en(b_en), .addr(b_addr),
        .wr_data_rdy(wr_data_rdy & gb), .wr_data(b_wr_data), .wr_data_en(b_wr_en),
        .wr_data_end(b_end_unused), .wr_data_mask(b_mask),
        .rd_data(rd_data), .rd_data_valid(rd_data_valid & gb));

    // ---- the IP's port ----
    assign cmd          = gb ? b_cmd : a_cmd;
    assign cmd_en       = a_en | b_en;
    assign addr         = gb ? (b_addr | B_BASE_WORDS) : a_addr;
    assign wr_data      = gb ? b_wr_data : a_wr_data;
    assign wr_data_en   = a_wr_en | b_wr_en;
    assign wr_data_mask = gb ? b_mask : 32'd0;
    assign b_owns       = gb;

    // ---- who holds the grant ----
    wire issue_read = (a_reading & a_rdy) | (b_en & (b_cmd == 3'b001));
    always @(posedge clk) begin
        if (rst) begin
            gb <= 1'b0; rd_out <= 1'b0; rd_age <= 12'd0; b_go <= 1'b0;
        end else begin
            if (a_init_done) b_go <= 1'b1;
            if (rd_data_valid || rd_age == 12'hFFF) begin
                rd_out <= 1'b0; rd_age <= 12'd0;
            end else if (rd_out)
                rd_age <= rd_age + 12'd1;
            if (issue_read) begin rd_out <= 1'b1; rd_age <= 12'd0; end
            if (!rd_out && !issue_read)
                gb <= a_req ? 1'b0 : (b_req ? 1'b1 : gb);
        end
    end
endmodule
