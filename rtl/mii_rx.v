`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// mii_rx.v  -  MII nibbles -> bytes into the RX FIFO   (rx_clk domain, 25 MHz)
//
// Skips preamble, syncs on the SFD (nibble 5 followed by D), pairs nibbles
// (low first) into bytes and writes {bad, last, byte} words into the FIFO.
// The FCS bytes are passed through (eth_rx ignores them).
//
// We only learn whether a frame is good at its END, so every byte is held one
// step before being written; when RX_DV falls the held byte goes out with
// last = 1 and bad = 1 if any of:
//   CRC residue wrong | RX_ER seen | FIFO overflow | odd nibble count |
//   frame shorter than 64 bytes (incl. FCS)
// =============================================================================
module mii_rx (
    input  wire       rx_clk,
    input  wire       rst,             // synchronous to rx_clk
    input  wire [3:0] rxd,
    input  wire       rx_dv,
    input  wire       rx_er,
    // to RX async_fifo (write side)
    output reg  [9:0] fifo_data,       // {bad, last, byte}
    output reg        fifo_wr,
    input  wire       fifo_full
);
    localparam [31:0] RESIDUE = 32'hDEBB_20E3;

    localparam [2:0] S_IDLE = 3'd0,    // waiting for RX_DV
                     S_PRE  = 3'd1,    // in preamble, waiting for SFD
                     S_DATA = 3'd2,
                     S_DROP = 3'd3,    // garbage frame: wait for RX_DV low
                     S_END  = 3'd4;    // write `last` one cycle later / when not full

    // input registers (put these in the IOB)
    reg  [3:0] rxd_q;
    reg        dv_q, er_q;
    always @(posedge rx_clk) begin
        rxd_q <= rxd;
        dv_q  <= rx_dv;
        er_q  <= rx_er;
    end

    reg  [2:0]  state;
    reg         hi;          // 1: low nibble of the current byte already captured
    reg  [3:0]  lo_nib;
    reg  [7:0]  held;        // byte waiting to be written
    reg         have_held;
    reg  [15:0] nbytes;
    reg  [31:0] crc;
    reg         er_seen, ovf;

    wire [7:0]  new_byte = {rxd_q, lo_nib};
    wire [31:0] crc_next;
    crc32_d8 u_crc (.crc_in(crc), .data(new_byte), .crc_out(crc_next));

    wire end_bad = (crc != RESIDUE) | er_seen | ovf | hi | (nbytes < 16'd64);

    always @(posedge rx_clk) begin
        fifo_wr <= 1'b0;
        if (rst) begin
            state     <= S_IDLE;
            hi        <= 1'b0;
            lo_nib    <= 4'h0;
            held      <= 8'h00;
            have_held <= 1'b0;
            nbytes    <= 16'd0;
            crc       <= 32'hFFFF_FFFF;
            er_seen   <= 1'b0;
            ovf       <= 1'b0;
            fifo_data <= 10'h0;
        end else begin
            case (state)
            S_IDLE: begin
                if (dv_q) begin
                    if (rxd_q == 4'h5) state <= S_PRE;
                    else if (rxd_q == 4'hD) begin          // preamble eaten by PHY
                        state <= S_DATA;
                        hi <= 1'b0; have_held <= 1'b0; nbytes <= 16'd0;
                        crc <= 32'hFFFF_FFFF; er_seen <= er_q; ovf <= 1'b0;
                    end else state <= S_DROP;
                end
            end

            S_PRE: begin
                if (!dv_q)               state <= S_IDLE;
                else if (rxd_q == 4'hD) begin
                    state     <= S_DATA;
                    hi        <= 1'b0;
                    have_held <= 1'b0;
                    nbytes    <= 16'd0;
                    crc       <= 32'hFFFF_FFFF;
                    er_seen   <= er_q;
                    ovf       <= 1'b0;
                end else if (rxd_q != 4'h5) state <= S_DROP;
            end

            S_DATA: begin
                if (dv_q) begin
                    if (er_q) er_seen <= 1'b1;
                    if (!hi) begin
                        lo_nib <= rxd_q;
                        hi     <= 1'b1;
                    end else begin
                        hi     <= 1'b0;
                        crc    <= crc_next;
                        nbytes <= nbytes + 16'd1;
                        if (have_held) begin                // write the previous byte
                            if (fifo_full) ovf <= 1'b1;
                            else if (!ovf) begin
                                fifo_data <= {1'b0, 1'b0, held};
                                fifo_wr   <= 1'b1;
                            end
                        end
                        held      <= new_byte;
                        have_held <= 1'b1;
                    end
                end else begin
                    // end of frame: write the held byte as `last`
                    if (have_held) begin
                        // a write issued last cycle may have just filled the FIFO
                        // (fifo_full is one cycle behind it): write `last` from S_END
                        if (fifo_full || fifo_wr) state <= S_END;
                        else begin
                            fifo_data <= {end_bad, 1'b1, held};
                            fifo_wr   <= 1'b1;
                            state     <= S_IDLE;
                        end
                    end else state <= S_IDLE;            // nothing was written
                end
            end

            S_END: begin                                 // write `last` once there is room
                if (!fifo_full) begin
                    fifo_data <= {end_bad, 1'b1, held};
                    fifo_wr   <= 1'b1;
                    state     <= S_IDLE;
                end
            end

            S_DROP: if (!dv_q) state <= S_IDLE;

            default: state <= S_IDLE;
            endcase
        end
    end
endmodule
`default_nettype wire
