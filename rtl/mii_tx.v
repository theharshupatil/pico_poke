`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// mii_tx.v  -  bytes from the TX FIFO -> MII nibbles   (tx_clk domain, 25 MHz)
//
// For every frame in the FIFO ({last, byte} words, FWFT):
//   7 x 0x55, 0xD5 (preamble + SFD), the frame bytes, 4 FCS bytes,
//   each byte LOW nibble first, then >= 24 idle cycles (inter-frame gap).
// The frame bytes must already include padding to 60 bytes (eth_tx does it).
// =============================================================================
module mii_tx #(
    parameter integer IFG_CYCLES = 24          // 12 byte-times
)(
    input  wire       tx_clk,
    input  wire       rst,             // synchronous to tx_clk
    // from TX async_fifo (read side, FWFT)
    input  wire [8:0] fifo_data,       // {last, byte}
    input  wire       fifo_empty,
    output reg        fifo_rd,
    // to PHY
    output reg  [3:0] txd,
    output reg        tx_en,
    // debug
    output reg        underrun         // sticky: FIFO ran empty before `last`
);
    localparam [2:0] S_IDLE = 3'd0,
                     S_PRE  = 3'd1,    // 15 x nibble 5, then nibble D
                     S_DATA = 3'd2,
                     S_FCS  = 3'd3,
                     S_IFG  = 3'd4;

    reg  [2:0]  state;
    reg  [4:0]  cnt;          // nibble / cycle counter inside a state
    reg         hi;           // 0: next nibble is the low half of a new byte
    reg  [3:0]  cur_hi;       // high nibble of the byte being sent
    reg         cur_last;
    reg  [31:0] crc;
    reg  [31:0] fcs;          // final FCS (= ~crc), shifted out LSB nibble first

    wire [31:0] crc_next;
    crc32_d8 u_crc (.crc_in(crc), .data(fifo_data[7:0]), .crc_out(crc_next));

    always @(posedge tx_clk) begin
        fifo_rd <= 1'b0;
        if (rst) begin
            state    <= S_IDLE;
            cnt      <= 5'd0;
            hi       <= 1'b0;
            cur_hi   <= 4'h0;
            cur_last <= 1'b0;
            crc      <= 32'hFFFF_FFFF;
            fcs      <= 32'h0;
            txd      <= 4'h0;
            tx_en    <= 1'b0;
            underrun <= 1'b0;
        end else begin
            case (state)
            S_IDLE: begin
                tx_en <= 1'b0;
                txd   <= 4'h0;
                if (!fifo_empty) begin
                    state <= S_PRE;
                    cnt   <= 5'd0;
                end
            end

            S_PRE: begin                              // 16 nibbles: 5 x15, D
                tx_en <= 1'b1;
                txd   <= (cnt == 5'd15) ? 4'hD : 4'h5;
                cnt   <= cnt + 5'd1;
                if (cnt == 5'd15) begin
                    state <= S_DATA;
                    hi    <= 1'b0;
                    crc   <= 32'hFFFF_FFFF;
                end
            end

            S_DATA: begin
                if (!hi) begin
                    // start of a new byte: take it from the FIFO
                    if (fifo_empty) begin
                        // should never happen (eth_tx writes whole frames fast)
                        underrun <= 1'b1;
                        tx_en    <= 1'b0;
                        state    <= S_IFG;          // abandon frame (bad FCS)
                        cnt      <= 5'd0;
                    end else begin
                        tx_en    <= 1'b1;
                        txd      <= fifo_data[3:0];
                        cur_hi   <= fifo_data[7:4];
                        cur_last <= fifo_data[8];
                        crc      <= crc_next;
                        fifo_rd  <= 1'b1;
                        hi       <= 1'b1;
                    end
                end else begin
                    tx_en <= 1'b1;
                    txd   <= cur_hi;
                    hi    <= 1'b0;
                    if (cur_last) begin
                        state <= S_FCS;
                        cnt   <= 5'd0;
                        fcs   <= ~crc;              // crc already includes this byte
                    end
                end
            end

            S_FCS: begin                              // 8 nibbles, LSB first
                tx_en <= 1'b1;
                txd   <= fcs[3:0];
                fcs   <= fcs >> 4;
                cnt   <= cnt + 5'd1;
                if (cnt == 5'd7) begin
                    state <= S_IFG;
                    cnt   <= 5'd0;
                end
            end

            S_IFG: begin
                tx_en <= 1'b0;
                txd   <= 4'h0;
                cnt   <= cnt + 5'd1;
                if (cnt == IFG_CYCLES[4:0] - 5'd1)
                    state <= S_IDLE;
            end

            default: state <= S_IDLE;
            endcase
        end
    end
endmodule
`default_nettype wire
