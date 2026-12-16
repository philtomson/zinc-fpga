// A byte link from the AE350 to the ZINC machine: an 8N1 UART pair at the
// machine's 2 Mbaud (25 clocks a bit at 50 MHz) with a 16-byte receive FIFO
// (the AE350 polls it far faster than a byte arrives, 5 us; a bigger one made the
// design fail to route), so the AE350 can speak the machine's serial protocol (host/protocol.ml)
// without a computer. txd goes to the machine's receiver, rxd comes from its
// transmitter. clk is the AE350's 50 MHz bus clock; rxd is asynchronous to it.
module ae350_link #(
    parameter CLOCKS_PER_BIT = 25
) (
    input  wire       clk,
    input  wire       rxd,
    output reg        txd = 1'b1,
    // transmit: pulse tx_send with the byte when tx_busy is low
    input  wire       tx_send,
    input  wire [7:0] tx_data,
    output wire       tx_busy,
    // receive: rx_valid says rx_data is the oldest byte; pulse rx_pop to drop it
    output wire       rx_valid,
    output wire [7:0] rx_data,
    input  wire       rx_pop,
    output reg        rx_overrun = 1'b0,    // a byte arrived with the FIFO full
    input  wire       rx_overrun_clear
);
    localparam CW = $clog2(2 * CLOCKS_PER_BIT);   // the receiver waits 1.5 bits

    // ---- transmitter ----
    reg [9:0]    tx_sh = 10'h3FF;           // stop, data (LSB first), start
    reg [3:0]    tx_n = 0;                  // bits left to send
    reg [CW-1:0] tx_c = 0;
    assign tx_busy = tx_n != 0;
    always @(posedge clk) begin
        if (tx_n == 0) begin
            if (tx_send) begin
                tx_sh <= {1'b1, tx_data, 1'b0};
                tx_n  <= 4'd10;
                tx_c  <= CLOCKS_PER_BIT - 1;
            end
        end else if (tx_c == 0) begin
            txd   <= tx_sh[0];
            tx_sh <= {1'b1, tx_sh[9:1]};
            tx_n  <= tx_n - 1'b1;
            tx_c  <= CLOCKS_PER_BIT - 1;
        end else tx_c <= tx_c - 1'b1;
        if (tx_n == 1 && tx_c == 0) txd <= 1'b1;
    end

    // ---- receiver ----
    reg [2:0]    rx_s = 3'b111;
    reg [CW-1:0] rx_c = 0;
    reg [3:0]    rx_i = 0;                  // 0: idle, 1..8: data bits, 9: stop
    reg [7:0]    rx_sh = 0;
    reg          got = 1'b0;
    reg          idle = 1'b0;               // the line has been high since the last frame
    always @(posedge clk) begin
        rx_s <= {rx_s[1:0], rxd};
        got <= 1'b0;
        if (rx_i == 0) begin
            // a falling edge: sample the first data bit 1.5 bits on. After a
            // frame with a low stop bit, wait for the line to go high first.
            if (rx_s[2]) idle <= 1'b1;
            else if (idle) begin idle <= 1'b0; rx_i <= 4'd1; rx_c <= CLOCKS_PER_BIT + CLOCKS_PER_BIT / 2 - 2; end
        end else if (rx_c != 0) rx_c <= rx_c - 1'b1;
        else begin
            rx_c <= CLOCKS_PER_BIT - 1;
            if (rx_i <= 8) begin rx_sh <= {rx_s[2], rx_sh[7:1]}; rx_i <= rx_i + 1'b1; end
            else begin rx_i <= 4'd0; got <= rx_s[2]; end   // stop bit must be high
        end
    end

    // ---- FIFO ----
    reg [7:0] mem [0:15];
    reg [3:0] wp = 0, rp = 0;
    reg [4:0] fill = 0;
    wire push = got && fill != 16;
    wire pop  = rx_pop && fill != 0;
    always @(posedge clk) begin
        if (push) begin mem[wp] <= rx_sh; wp <= wp + 1'b1; end
        if (pop) rp <= rp + 1'b1;
        fill <= fill + push - pop;
        if (got && fill == 16) rx_overrun <= 1'b1;
        else if (rx_overrun_clear) rx_overrun <= 1'b0;
    end
    assign rx_valid = fill != 0;
    assign rx_data  = mem[rp];
endmodule
