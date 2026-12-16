`timescale 1ns/1ps
`default_nettype none

module btn_to_req #(
    parameter integer JOG_STEPS = 1            // steps per press (1–9 in v1)
)(
    input  wire        clk,
    input  wire        rst,
    // 1-cycle press pulses from sync_debounce (.rise)
    input  wire        right_rise,   // SW6 -> H +
    input  wire        left_rise,    // SW3 -> H -
    input  wire        up_rise,      // SW4 -> V +
    input  wire        down_rise,    // SW2 -> V -
    input  wire        abort_rise,   // SW5 -> abort
    // to / from pico_cmd
    input  wire        busy,
    output reg         req_valid,    // 1-cycle pulse
    output reg  [1:0]  req_axis,     // 0 = H (Motor A), 1 = V (Motor A'), 2/3 reserved
    output reg         req_dir,      // 1 = +, 0 = -
    output reg  [15:0] req_steps,    // = JOG_STEPS
    output reg         abort_req     // 1-cycle pulse
);

    localparam [15:0] STEPS = JOG_STEPS[15:0];
    localparam [1:0]  AX_H  = 2'd0,
                      AX_V  = 2'd1;

    always @(posedge clk) begin
        // defaults: pulses are 0 unless a branch below sets them
        req_valid <= 1'b0;
        abort_req <= 1'b0;

        if (rst) begin
            req_axis  <= AX_H;               // not required, but no X in waveforms
            req_dir   <= 1'b0;
            req_steps <= STEPS;
        end else if (abort_rise) begin       // abort: checked first, never dropped
            abort_req <= 1'b1;
        end else if (!busy) begin            // moves only when pico_cmd is free
            if (up_rise) begin               // priority: up > down > right > left
                req_valid <= 1'b1;
                req_axis  <= AX_V;
                req_dir   <= 1'b1;
                req_steps <= STEPS;
            end else if (down_rise) begin
                req_valid <= 1'b1;
                req_axis  <= AX_V;
                req_dir   <= 1'b0;
                req_steps <= STEPS;
            end else if (right_rise) begin
                req_valid <= 1'b1;
                req_axis  <= AX_H;
                req_dir   <= 1'b1;
                req_steps <= STEPS;
            end else if (left_rise) begin
                req_valid <= 1'b1;
                req_axis  <= AX_H;
                req_dir   <= 1'b0;
                req_steps <= STEPS;
            end
        end
    end

endmodule
`default_nettype wire
