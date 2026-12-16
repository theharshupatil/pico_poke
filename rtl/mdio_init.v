`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// mdio_init.v  -  configure the 88E1111 PHY once after reset     (200 MHz)
//
// Two Clause-22 MDIO writes (MDC = clk / (2*MDC_DIV), 2.5 MHz by default):
//   1. reg 9  (1000BASE-T control) = REG9_VAL  -> stop advertising 1000 Mb/s
//   2. reg 0  (control)            = REG0_VAL  -> soft reset + restart auto-neg
// so ANY link partner (gigabit laptop included) settles at 100 Mb/s = MII.
// Frame: 32 x '1' | 01 | 01 | PHYAD[4:0] | REGAD[4:0] | 10 | DATA[15:0]
// MDIO changes on MDC falling edges; the PHY samples on rising edges.
//
// !!! VERIFY REG9_VAL / REG0_VAL against the 88E1111 datasheet before the
//     first bitstream (bits 9:8 of reg 9 = 1000 FD/HD advertisement; reg 0
//     bit 15 = soft reset, bit 12 = auto-neg enable, bit 9 = restart AN).
//     A wrong value can only break the link, it cannot damage anything.
// =============================================================================
module mdio_init #(
    parameter [4:0]   PHY_ADDR = 5'b00111,     // KC705 strap value
    parameter integer MDC_DIV  = 40,           // half-period in clk cycles
    parameter [15:0]  REG9_VAL = 16'h0000,
    parameter [15:0]  REG0_VAL = 16'h9200
)(
    input  wire clk,
    input  wire rst,
    input  wire start,          // 1-cycle: PHY is out of reset and awake
    output reg  mdc,
    inout  wire mdio,
    output reg  done            // level: both writes finished
);
    localparam integer DW = $clog2(MDC_DIV + 1);
    localparam integer DL_I = MDC_DIV - 1;
    localparam [DW-1:0] DIV_LAST = DL_I[DW-1:0];

    reg          mdio_oe, mdio_out;
    assign mdio = mdio_oe ? mdio_out : 1'bz;

    reg [DW-1:0] div;
    reg [63:0]   sh;
    reg [6:0]    bits;          // bits still to clock out
    reg [1:0]    widx;          // which write
    reg [3:0]    idle;          // released MDC cycles between frames
    reg [1:0]    st;
    localparam [1:0] S_IDLE = 2'd0, S_SHIFT = 2'd1, S_GAP = 2'd2, S_DONE = 2'd3;

    function [63:0] frame;
        input [4:0]  reg_a;
        input [15:0] val;
        frame = {32'hFFFF_FFFF, 2'b01, 2'b01, PHY_ADDR, reg_a, 2'b10, val};
    endfunction

    wire tick = (div == DIV_LAST);   // half MDC period elapsed

    always @(posedge clk) begin
        if (rst) begin
            mdc <= 1'b0; mdio_oe <= 1'b0; mdio_out <= 1'b1;
            div <= {DW{1'b0}}; sh <= 64'd0; bits <= 7'd0; widx <= 2'd0;
            idle <= 4'd0; st <= S_IDLE; done <= 1'b0;
        end else begin
            div <= tick ? {DW{1'b0}} : div + 1'b1;
            case (st)
            S_IDLE: begin
                mdc <= 1'b0;
                if (start) begin
                    sh       <= frame(5'd9, REG9_VAL);
                    bits     <= 7'd64;
                    widx     <= 2'd0;
                    mdio_oe  <= 1'b1;
                    mdio_out <= 1'b1;          // first preamble bit
                    div      <= {DW{1'b0}};
                    st       <= S_SHIFT;
                end
            end
            S_SHIFT: if (tick) begin
                if (!mdc) begin
                    mdc <= 1'b1;               // rising: PHY samples sh[63]
                end else begin
                    mdc  <= 1'b0;              // falling: present the next bit
                    sh   <= sh << 1;
                    bits <= bits - 7'd1;
                    if (bits == 7'd1) begin
                        mdio_oe <= 1'b0;       // frame done, release the line
                        idle    <= 4'd0;
                        st      <= S_GAP;
                    end else begin
                        mdio_out <= sh[62];
                    end
                end
            end
            S_GAP: if (tick) begin
                mdc <= ~mdc;
                if (mdc) begin                 // count full MDC cycles
                    idle <= idle + 4'd1;
                    if (idle == 4'd7) begin
                        if (widx == 2'd0) begin
                            widx     <= 2'd1;
                            sh       <= frame(5'd0, REG0_VAL);
                            bits     <= 7'd64;
                            mdio_oe  <= 1'b1;
                            mdio_out <= 1'b1;
                            st       <= S_SHIFT;
                        end else begin
                            st   <= S_DONE;
                        end
                    end
                end
            end
            default: begin                     // S_DONE
                mdc  <= 1'b0;
                done <= 1'b1;
            end
            endcase
        end
    end
endmodule
`default_nettype wire
