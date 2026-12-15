// Copied from c_parser_hotwright (blocks/processors/gowin-ae350/ae350_ddr3_ahb.v)
// with two additions: the READ_BUFFER parameter (0 drops the 256-bit buffer,
// 700 flip-flops and a lookup that the routing could not afford) and the [req] output, which says a command is waiting for
// the DDR3 port, for the arbiter in ddr3_share.v.
//
// ae350_ddr3_ahb -- the AE350's data-memory port (DDR_H*, a 64-bit AHB-Lite
// master inside the AE350_SOC) onto the native user port of Gowin's DDR3
// Memory Interface IP (Controller mode, 1:4, x32: one 256-bit word per BL8
// burst = 32 bytes = one A25 cache line).
//
// WHAT IT DOES. Every AHB transfer is one native command:
//   - a write beat is a masked 256-bit write: HWDATA copied to all four 64-bit
//     lanes, every byte but the beat's own masked off (Gowin's wr_data_mask is
//     active high: 1 = byte left alone). A cache-line write-back (four beats)
//     is four commands -- simple, not fast.
//   - a read fetches the 256-bit word holding the address into a one-line
//     buffer and returns the beat's lane. Later reads in the same 32 bytes --
//     the other three beats of a line fill -- come from the buffer with one
//     wait state. ANY write drops the buffer, so it can never return stale
//     data as long as this bridge is the only way into the DDR3.
// HRESP is always OKAY. Addresses wrap at 2**ADDR_BITS bytes.
//
// TIMING. Gowin's timing model gives the AE350_SOC macro's DDR_H* inputs about
// 5 ns of the cycle at the macro itself (Tang-PSX, core-reference AE350-006),
// so HRDATA and HREADY come straight from flops here. Its DDR_H* outputs are
// late too: compared and muxed in the address phase, they left 0.04 ns at
// 100 MHz, so the address is registered first and the buffer looked up from
// the flop -- the wait state above.
//
// THE NATIVE PORT (Gowin DDR3 IP, as measured on this board by Tang-PSX,
// core-reference DDR3-002/003): cmd 000 = write, 001 = read, taken when cmd_en
// and cmd_ready are both high; a write's data goes with wr_data_en/wr_data_end
// in the same cycle as its command, which also needs wr_data_rdy; reads return
// in order on rd_data_valid and cannot be held off -- this bridge never has
// more than one read in flight. addr counts 32-bit words, so a 256-bit word is
// {byte address[ADDR_BITS-1:5], 3'b000}. burst, sr_req and ref_req are tied low
// by the caller.
//
// Nothing is issued until init_calib_complete: a CPU access before then just
// waits (HREADY low).
`timescale 1ns / 1ps

module ae350_ddr3_ahb #(
    parameter ADDR_BITS = 30,                 // bytes of DDR3 mapped: 2**30 = 1 GiB
    parameter READ_BUFFER = 1                 // 0: no one-line read buffer (every read goes to the DDR3)
) (
    input  wire         clk,                  // the AE350's DDR_CLK and the IP's clk_out
    input  wire         rstn,                 // synchronous to clk
    input  wire         calib,                // init_calib_complete

    // the AE350's DDR_H* port (the AE350 is the master)
    input  wire [31:0]  haddr,
    input  wire [1:0]   htrans,
    input  wire         hwrite,
    input  wire [2:0]   hsize,
    input  wire [63:0]  hwdata,
    output reg  [63:0]  hrdata,
    output reg          hready,
    output wire         hresp,
    output wire [2:0]   dbg_st,               // the state below, for a bring-up trace
    output wire         req,                  // a command is waiting for the port

    // Gowin DDR3 native port
    input  wire         cmd_ready,
    output wire [2:0]   cmd,
    output wire         cmd_en,
    output wire [28:0]  addr,
    input  wire         wr_data_rdy,
    output wire [255:0] wr_data,
    output wire         wr_data_en,
    output wire         wr_data_end,
    output wire [31:0]  wr_data_mask,
    input  wire [255:0] rd_data,
    input  wire         rd_data_valid
);
    localparam TAG = ADDR_BITS - 5;           // bits naming a 32-byte line

    localparam S_IDLE  = 3'd0,                // HREADY high: an address phase may complete
               S_WDAT  = 3'd1,                // write data phase, first cycle: HWDATA valid
               S_WCMD  = 3'd2,                // write command waiting on the IP
               S_RCMD  = 3'd3,                // read command waiting on the IP
               S_RWAIT = 3'd4,                // read issued, waiting on rd_data_valid
               S_RLOOK = 3'd5;                // read: the buffer, or the DDR3?
    reg  [2:0]           st;
    reg  [ADDR_BITS-1:0] a_q;                 // byte address of the transfer in its data phase
    reg  [2:0]           size_q;
    reg  [63:0]          wd_q;
    reg  [TAG-1:0]       line_tag;
    reg                  line_ok;
    reg  [255:0]         line;

    // bytes of the 64-bit lane a transfer of this size at this address touches
    function [7:0] lane_bytes(input [2:0] size, input [2:0] a);
        case (size)
            3'd0:    lane_bytes = 8'h01 << a;
            3'd1:    lane_bytes = 8'h03 << {a[2:1], 1'b0};
            3'd2:    lane_bytes = 8'h0F << {a[2], 2'b00};
            default: lane_bytes = 8'hFF;
        endcase
    endfunction

    function [63:0] lane_of(input [255:0] w, input [1:0] l);
        case (l)
            2'd0:    lane_of = w[63:0];
            2'd1:    lane_of = w[127:64];
            2'd2:    lane_of = w[191:128];
            default: lane_of = w[255:192];
        endcase
    endfunction

    wire accept = hready && htrans[1];        // NONSEQ or SEQ; IDLE and BUSY carry nothing
    wire hit    = READ_BUFFER != 0 && line_ok && a_q[ADDR_BITS-1:5] == line_tag;

    always @(posedge clk) begin
        if (!rstn) begin
            st <= S_IDLE; hready <= 1'b1; line_ok <= 1'b0;
        end else case (st)
            S_IDLE:
                if (accept) begin
                    a_q    <= haddr[ADDR_BITS-1:0];
                    size_q <= hsize;
                    hready <= 1'b0;
                    if (hwrite) begin
                        line_ok <= 1'b0;      // any write drops the read buffer
                        st      <= S_WDAT;
                    end else
                        st      <= S_RLOOK;
                end
            S_RLOOK:
                if (hit) begin
                    hrdata <= lane_of(line, a_q[4:3]);
                    hready <= 1'b1;
                    st     <= S_IDLE;
                end else
                    st     <= S_RCMD;
            S_WDAT: begin wd_q <= hwdata; st <= S_WCMD; end
            S_WCMD:
                if (cmd_en) begin hready <= 1'b1; st <= S_IDLE; end
            S_RCMD:
                if (cmd_en) st <= S_RWAIT;
            S_RWAIT:
                if (rd_data_valid) begin
                    line     <= rd_data;
                    line_tag <= a_q[ADDR_BITS-1:5];
                    line_ok  <= 1'b1;
                    hrdata   <= lane_of(rd_data, a_q[4:3]);
                    hready   <= 1'b1;
                    st       <= S_IDLE;
                end
            default: begin st <= S_IDLE; hready <= 1'b1; end
        endcase
    end

    wire is_wr = st == S_WCMD;
    assign cmd_en       = calib && cmd_ready && (st == S_RCMD || (is_wr && wr_data_rdy));
    assign cmd          = is_wr ? 3'b000 : 3'b001;
    assign addr         = {{(29 - (ADDR_BITS - 2)){1'b0}}, a_q[ADDR_BITS-1:5], 3'b000};
    assign wr_data      = {4{wd_q}};
    assign wr_data_en   = cmd_en && is_wr;
    assign wr_data_end  = cmd_en && is_wr;
    assign wr_data_mask = ~({24'h0, lane_bytes(size_q, a_q[2:0])} << {a_q[4:3], 3'b000});
    assign hresp        = 1'b0;
    assign dbg_st       = st;
    assign req          = st == S_RCMD || st == S_WCMD;
endmodule
