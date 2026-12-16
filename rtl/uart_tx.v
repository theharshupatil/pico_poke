`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// uart_tx.v  -  8N1, LSB first (debug printer only, not in the motor path)
// =============================================================================
module uart_tx #(
    parameter integer CLKS_PER_BIT = 1736          // 200 MHz / 115200
)(
    input  wire       clk,
    input  wire       rst,
    input  wire [7:0] data,
    input  wire       start,      // 1-cycle pulse; ignored while busy
    output reg        tx,         // idle = 1
    output wire       busy
);
    localparam integer CW = $clog2(CLKS_PER_BIT + 1);
    localparam integer BL_I = CLKS_PER_BIT - 1;
    localparam [CW-1:0] BIT_LAST = BL_I[CW-1:0];

    reg [CW-1:0] cnt;
    reg [3:0]    nbit;            // 0 = start bit, 1..8 = data, 9 = stop
    reg [7:0]    sh;
    reg          active;

    assign busy = active;

    always @(posedge clk) begin
        if (rst) begin
            tx <= 1'b1; cnt <= {CW{1'b0}}; nbit <= 4'd0; sh <= 8'd0; active <= 1'b0;
        end else if (!active) begin
            tx <= 1'b1;
            if (start) begin
                sh     <= data;
                active <= 1'b1;
                nbit   <= 4'd0;
                cnt    <= {CW{1'b0}};
                tx     <= 1'b0;                     // start bit
            end
        end else if (cnt == BIT_LAST) begin
            cnt <= {CW{1'b0}};
            if (nbit == 4'd9) begin
                active <= 1'b0;
                tx     <= 1'b1;
            end else begin
                nbit <= nbit + 4'd1;
                if (nbit == 4'd8) tx <= 1'b1;       // stop bit
                else begin
                    tx <= sh[0];
                    sh <= sh >> 1;
                end
            end
        end else begin
            cnt <= cnt + 1'b1;
        end
    end
endmodule
`default_nettype wire
