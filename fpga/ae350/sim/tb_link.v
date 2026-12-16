// ae350_link against itself and a bit-banging "machine": loopback, framing,
// a full FIFO and back-to-back bytes. Run with sim/run_link.sh.
`timescale 1ns/1ps
module tb_link;
    reg clk = 0; always #10 clk = ~clk;
    wire txd; reg rxd = 1'b1;
    reg tx_send = 0; reg [7:0] tx_data = 0; wire tx_busy;
    wire rx_valid; wire [7:0] rx_data; reg rx_pop = 0; wire rx_overrun; reg clr = 0;
    ae350_link dut (.clk(clk), .rxd(rxd), .txd(txd), .tx_send(tx_send), .tx_data(tx_data),
        .tx_busy(tx_busy), .rx_valid(rx_valid), .rx_data(rx_data), .rx_pop(rx_pop),
        .rx_overrun(rx_overrun), .rx_overrun_clear(clr));
    integer errors = 0;

    task send(input [7:0] b);
        begin
            while (tx_busy) @(posedge clk);
            tx_data <= b; tx_send <= 1; @(posedge clk); tx_send <= 0; @(posedge clk);
        end
    endtask
    // what the machine sees on txd: sample at bit centres
    reg [7:0] got [0:255]; integer ngot = 0;
    reg [7:0] sh; integer i;
    always @(negedge txd) begin
        repeat (37) @(posedge clk);
        for (i = 0; i < 8; i = i + 1) begin sh = {txd, sh[7:1]}; repeat (25) @(posedge clk); end
        if (!txd) begin $display("FAIL: no stop bit"); errors = errors + 1; end
        got[ngot] = sh; ngot = ngot + 1;
    end
    // the machine's transmitter, with an optional clock offset (ppm-ish: extra clocks per byte)
    task machine_send(input [7:0] b);
        integer k;
        begin
            rxd = 0; repeat (25) @(posedge clk);
            for (k = 0; k < 8; k = k + 1) begin rxd = b[k]; repeat (25) @(posedge clk); end
            rxd = 1; repeat (25) @(posedge clk);
        end
    endtask
    task expect_rx(input [7:0] b);
        begin
            if (!rx_valid) begin $display("FAIL: nothing to read, wanted %h", b); errors = errors + 1; end
            else begin
                if (rx_data !== b) begin $display("FAIL: read %h, wanted %h", rx_data, b); errors = errors + 1; end
                rx_pop <= 1; @(posedge clk); rx_pop <= 0; @(posedge clk);
            end
        end
    endtask

    integer n;
    initial begin
        repeat (10) @(posedge clk);
        // transmit a few bytes back to back
        send(8'h55); send(8'h00); send(8'hFF); send(8'hA5); send(8'h50);
        while (tx_busy) @(posedge clk);
        repeat (50) @(posedge clk);
        if (ngot != 5 || got[0] !== 8'h55 || got[1] !== 8'h00 || got[2] !== 8'hFF || got[3] !== 8'hA5 || got[4] !== 8'h50) begin
            $display("FAIL: transmitted %0d bytes: %h %h %h %h %h", ngot, got[0], got[1], got[2], got[3], got[4]);
            errors = errors + 1;
        end
        // receive back to back, then read them
        machine_send(8'h5A); machine_send(8'h00); machine_send(8'hFF); machine_send(8'h01);
        expect_rx(8'h5A); expect_rx(8'h00); expect_rx(8'hFF); expect_rx(8'h01);
        if (rx_valid) begin $display("FAIL: FIFO should be empty"); errors = errors + 1; end
        // a 16-byte burst fits
        for (n = 0; n < 16; n = n + 1) machine_send(n[7:0] ^ 8'hC3);
        for (n = 0; n < 16; n = n + 1) expect_rx(n[7:0] ^ 8'hC3);
        if (rx_overrun) begin $display("FAIL: overrun with 16 bytes"); errors = errors + 1; end
        // a long reply read as it arrives is kept whole
        fork
            for (n = 0; n < 54; n = n + 1) machine_send(n[7:0] ^ 8'h3C);
            begin : reader
                integer r; r = 0;
                while (r < 54) begin
                    @(posedge clk);
                    if (rx_valid) begin expect_rx(r[7:0] ^ 8'h3C); r = r + 1; end
                end
            end
        join
        if (rx_overrun) begin $display("FAIL: overrun with a reader"); errors = errors + 1; end
        // overfill: 16 kept, the rest dropped and flagged
        for (n = 0; n < 20; n = n + 1) machine_send(n[7:0]);
        if (!rx_overrun) begin $display("FAIL: no overrun flag"); errors = errors + 1; end
        for (n = 0; n < 16; n = n + 1) expect_rx(n[7:0]);
        if (rx_valid) begin $display("FAIL: should be empty after 16"); errors = errors + 1; end
        clr <= 1; @(posedge clk); clr <= 0; @(posedge clk);
        if (rx_overrun) begin $display("FAIL: overrun not cleared"); errors = errors + 1; end
        // a framing error (stop bit low) is dropped
        rxd = 0; repeat (25) @(posedge clk);
        for (n = 0; n < 8; n = n + 1) begin rxd = 1; repeat (25) @(posedge clk); end
        rxd = 0; repeat (25) @(posedge clk); rxd = 1; repeat (100) @(posedge clk);
        if (rx_valid) begin $display("FAIL: framing error accepted"); errors = errors + 1; end
        if (errors == 0) $display("PASS"); else $display("%0d FAILURES", errors);
        $finish;
    end
    initial begin #20_000_000; $display("FAIL: timeout"); $finish; end
endmodule
