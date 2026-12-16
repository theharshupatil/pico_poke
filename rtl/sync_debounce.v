`timescale 1ns/1ps
`default_nettype none

module sync_debounce #(
    parameter integer DEBOUNCE_CYCLES = 2_000_000   // 10 ms at 200 MHz
)(
    input  wire clk,
    input  wire rst,
    input  wire btn_in,    // raw pin, asynchronous, bouncy, active-high
    output reg  btn_out,   // debounced level
    output reg  rise       // 1-cycle pulse when btn_out goes 0 -> 1
);

    // ---- counter sizing ---------------------------------------------------
    localparam integer CW     = $clog2(DEBOUNCE_CYCLES + 1);
    localparam integer LAST_I = DEBOUNCE_CYCLES - 1;
    localparam [CW-1:0] LAST  = LAST_I[CW-1:0];   // flip after N disagreeing cycles

    // ---- 2-FF synchronizer (no reset needed) -------------------------------
    (* ASYNC_REG = "TRUE" *) reg btn_mid, btn_sync;
    always @(posedge clk) begin
        btn_mid  <= btn_in;
        btn_sync <= btn_mid;
    end

    // ---- debounce: btn_out follows btn_sync only after N cycles of disagreement
    reg [CW-1:0] counter;

    always @(posedge clk) begin
        rise <= 1'b0;                            // default: pulse is 0

        if (rst) begin
            btn_out <= 1'b0;
            counter <= {CW{1'b0}};
        end else if (btn_sync == btn_out) begin
            counter <= {CW{1'b0}};               // agree: nothing changing
        end else if (counter == LAST) begin
            btn_out <= btn_sync;                 // disagreed long enough: accept
            counter <= {CW{1'b0}};
            rise    <= btn_sync;                 // 1 only on a 0 -> 1 change
        end else begin
            counter <= counter + 1'b1;           // still disagreeing: count
        end
    end

endmodule
`default_nettype wire
