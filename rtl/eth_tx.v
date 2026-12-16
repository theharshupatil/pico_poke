`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// eth_tx.v  -  build ARP and TCP frames into the TX FIFO        (200 MHz)
//
// Two request ports; ARP wins if both are pending. For TCP:
//   1. SUM_HDR : one 16-bit word per cycle into two one's-complement sums
//                (IP header checksum, TCP pseudo-header + header checksum)
//   2. SUM_PL  : read the payload from tcp_client (pl_addr -> pl_data, 1-cycle
//                latency), copy it locally and add it to the TCP sum
//   3. FOLD    : fold carries, invert
//   4. STREAM  : write every byte {last, byte} into the FIFO, no gaps except
//                while the FIFO is full; frames are zero-padded to 60 bytes.
// The FCS and preamble are added later by mii_tx.
// =============================================================================
module eth_tx #(
    parameter [47:0] LOCAL_MAC  = 48'h02_00_00_00_00_01,
    parameter [31:0] LOCAL_IP   = 32'hC0A8_89D2,
    parameter [31:0] PEER_IP    = 32'hC0A8_8932,
    parameter [15:0] PEER_PORT  = 16'd23,
    parameter [15:0] TCP_WINDOW = 16'd1024
)(
    input  wire        clk,
    input  wire        rst,
    input  wire [47:0] peer_mac,
    // ARP request port
    input  wire        arp_tx_req,
    input  wire        arp_tx_is_reply,
    input  wire [47:0] arp_tx_tha,
    input  wire [31:0] arp_tx_tpa,
    output reg         arp_tx_ack,
    // TCP request port
    input  wire        tcp_tx_req,
    input  wire [7:0]  tcp_tx_flags,
    input  wire [31:0] tcp_tx_seq,
    input  wire [31:0] tcp_tx_ack_num,
    input  wire [6:0]  tcp_tx_len,
    input  wire [15:0] cur_local_port,
    output reg         tcp_tx_ack,
    output reg  [5:0]  pl_addr,
    input  wire [7:0]  pl_data,
    // to TX async_fifo (write side)
    output reg  [8:0]  fifo_data,        // {last, byte}
    output reg         fifo_wr,
    input  wire        fifo_full
);
    localparam [2:0] S_IDLE    = 3'd0,
                     S_SUM_HDR = 3'd1,
                     S_SUM_PL  = 3'd2,
                     S_FOLD1   = 3'd3,
                     S_STREAM  = 3'd4;

    reg  [2:0]  state;
    reg         is_arp;
    // latched request fields
    reg         r_reply;
    reg  [47:0] r_tha, r_dmac;
    reg  [31:0] r_tpa;
    reg  [7:0]  r_flags;
    reg  [31:0] r_seq, r_ack;
    reg  [6:0]  r_len;
    reg  [15:0] r_sport;
    reg  [15:0] ip_id;

    reg  [7:0]  pbuf [0:63];      // local payload copy
    reg  [4:0]  wi;               // header word index
    reg  [6:0]  pi;               // payload index (issue side)
    // payload read pipeline: pl_addr is a register here, tcp_client registers
    // pl_data, so data for an address issued at edge n is usable at edge n+2
    reg         pv_a, pv_b;
    reg  [5:0]  pq_a, pq_b;
    reg  [31:0] ip_acc, tcp_acc;
    reg  [15:0] ip_csum, tcp_csum;
    reg  [6:0]  bi;               // byte index while streaming
    reg  [6:0]  flen;             // frame length (bytes, before FCS)

    wire [15:0] ip_total  = 16'd40 + {9'd0, r_len};
    wire [15:0] tcp_seg   = 16'd20 + {9'd0, r_len};

    // ---- header words for the checksums ----
    // IP header (10 words, checksum word = 0)
    reg [15:0] ip_word;
    always @* begin
        case (wi)
            5'd0: ip_word = 16'h4500;
            5'd1: ip_word = ip_total;
            5'd2: ip_word = ip_id;
            5'd3: ip_word = 16'h4000;
            5'd4: ip_word = 16'h4006;          // TTL 64, protocol 6
            5'd5: ip_word = 16'h0000;
            5'd6: ip_word = LOCAL_IP[31:16];
            5'd7: ip_word = LOCAL_IP[15:0];
            5'd8: ip_word = PEER_IP[31:16];
            5'd9: ip_word = PEER_IP[15:0];
            default: ip_word = 16'h0000;
        endcase
    end
    // TCP pseudo-header (6 words) + TCP header (10 words, checksum = 0)
    reg [15:0] tcp_word;
    always @* begin
        case (wi)
            5'd0:  tcp_word = LOCAL_IP[31:16];
            5'd1:  tcp_word = LOCAL_IP[15:0];
            5'd2:  tcp_word = PEER_IP[31:16];
            5'd3:  tcp_word = PEER_IP[15:0];
            5'd4:  tcp_word = 16'h0006;
            5'd5:  tcp_word = tcp_seg;
            5'd6:  tcp_word = r_sport;
            5'd7:  tcp_word = PEER_PORT;
            5'd8:  tcp_word = r_seq[31:16];
            5'd9:  tcp_word = r_seq[15:0];
            5'd10: tcp_word = r_ack[31:16];
            5'd11: tcp_word = r_ack[15:0];
            5'd12: tcp_word = {8'h50, r_flags};
            5'd13: tcp_word = TCP_WINDOW;
            default: tcp_word = 16'h0000;     // checksum + urgent
        endcase
    end

    // ---- byte to stream at index bi ----
    reg [7:0] tcp_byte, arp_byte;
    always @* begin
        case (bi)
            7'd0:  tcp_byte = r_dmac[47:40];  7'd1:  tcp_byte = r_dmac[39:32];
            7'd2:  tcp_byte = r_dmac[31:24];  7'd3:  tcp_byte = r_dmac[23:16];
            7'd4:  tcp_byte = r_dmac[15:8];   7'd5:  tcp_byte = r_dmac[7:0];
            7'd6:  tcp_byte = LOCAL_MAC[47:40]; 7'd7:  tcp_byte = LOCAL_MAC[39:32];
            7'd8:  tcp_byte = LOCAL_MAC[31:24]; 7'd9:  tcp_byte = LOCAL_MAC[23:16];
            7'd10: tcp_byte = LOCAL_MAC[15:8];  7'd11: tcp_byte = LOCAL_MAC[7:0];
            7'd12: tcp_byte = 8'h08;          7'd13: tcp_byte = 8'h00;
            7'd14: tcp_byte = 8'h45;          7'd15: tcp_byte = 8'h00;
            7'd16: tcp_byte = ip_total[15:8]; 7'd17: tcp_byte = ip_total[7:0];
            7'd18: tcp_byte = ip_id[15:8];    7'd19: tcp_byte = ip_id[7:0];
            7'd20: tcp_byte = 8'h40;          7'd21: tcp_byte = 8'h00;
            7'd22: tcp_byte = 8'h40;          7'd23: tcp_byte = 8'h06;
            7'd24: tcp_byte = ip_csum[15:8];  7'd25: tcp_byte = ip_csum[7:0];
            7'd26: tcp_byte = LOCAL_IP[31:24]; 7'd27: tcp_byte = LOCAL_IP[23:16];
            7'd28: tcp_byte = LOCAL_IP[15:8];  7'd29: tcp_byte = LOCAL_IP[7:0];
            7'd30: tcp_byte = PEER_IP[31:24];  7'd31: tcp_byte = PEER_IP[23:16];
            7'd32: tcp_byte = PEER_IP[15:8];   7'd33: tcp_byte = PEER_IP[7:0];
            7'd34: tcp_byte = r_sport[15:8];   7'd35: tcp_byte = r_sport[7:0];
            7'd36: tcp_byte = PEER_PORT[15:8]; 7'd37: tcp_byte = PEER_PORT[7:0];
            7'd38: tcp_byte = r_seq[31:24];   7'd39: tcp_byte = r_seq[23:16];
            7'd40: tcp_byte = r_seq[15:8];    7'd41: tcp_byte = r_seq[7:0];
            7'd42: tcp_byte = r_ack[31:24];   7'd43: tcp_byte = r_ack[23:16];
            7'd44: tcp_byte = r_ack[15:8];    7'd45: tcp_byte = r_ack[7:0];
            7'd46: tcp_byte = 8'h50;          7'd47: tcp_byte = r_flags;
            7'd48: tcp_byte = TCP_WINDOW[15:8]; 7'd49: tcp_byte = TCP_WINDOW[7:0];
            7'd50: tcp_byte = tcp_csum[15:8]; 7'd51: tcp_byte = tcp_csum[7:0];
            7'd52: tcp_byte = 8'h00;          7'd53: tcp_byte = 8'h00;
            default: tcp_byte = (bi < (7'd54 + r_len)) ? pbuf[bi[5:0] - 6'd54] : 8'h00;
        endcase
    end
    always @* begin
        case (bi)
            7'd0:  arp_byte = r_dmac[47:40];  7'd1:  arp_byte = r_dmac[39:32];
            7'd2:  arp_byte = r_dmac[31:24];  7'd3:  arp_byte = r_dmac[23:16];
            7'd4:  arp_byte = r_dmac[15:8];   7'd5:  arp_byte = r_dmac[7:0];
            7'd6:  arp_byte = LOCAL_MAC[47:40]; 7'd7:  arp_byte = LOCAL_MAC[39:32];
            7'd8:  arp_byte = LOCAL_MAC[31:24]; 7'd9:  arp_byte = LOCAL_MAC[23:16];
            7'd10: arp_byte = LOCAL_MAC[15:8];  7'd11: arp_byte = LOCAL_MAC[7:0];
            7'd12: arp_byte = 8'h08;          7'd13: arp_byte = 8'h06;
            7'd14: arp_byte = 8'h00;          7'd15: arp_byte = 8'h01;
            7'd16: arp_byte = 8'h08;          7'd17: arp_byte = 8'h00;
            7'd18: arp_byte = 8'h06;          7'd19: arp_byte = 8'h04;
            7'd20: arp_byte = 8'h00;          7'd21: arp_byte = r_reply ? 8'h02 : 8'h01;
            7'd22: arp_byte = LOCAL_MAC[47:40]; 7'd23: arp_byte = LOCAL_MAC[39:32];
            7'd24: arp_byte = LOCAL_MAC[31:24]; 7'd25: arp_byte = LOCAL_MAC[23:16];
            7'd26: arp_byte = LOCAL_MAC[15:8];  7'd27: arp_byte = LOCAL_MAC[7:0];
            7'd28: arp_byte = LOCAL_IP[31:24]; 7'd29: arp_byte = LOCAL_IP[23:16];
            7'd30: arp_byte = LOCAL_IP[15:8];  7'd31: arp_byte = LOCAL_IP[7:0];
            7'd32: arp_byte = r_tha[47:40];   7'd33: arp_byte = r_tha[39:32];
            7'd34: arp_byte = r_tha[31:24];   7'd35: arp_byte = r_tha[23:16];
            7'd36: arp_byte = r_tha[15:8];    7'd37: arp_byte = r_tha[7:0];
            7'd38: arp_byte = r_tpa[31:24];   7'd39: arp_byte = r_tpa[23:16];
            7'd40: arp_byte = r_tpa[15:8];    7'd41: arp_byte = r_tpa[7:0];
            default: arp_byte = 8'h00;        // padding to 60
        endcase
    end

    // FIFO write is combinational so it can react to `fifo_full` in the same
    // cycle (a registered write would be one cycle late and lose a byte when
    // the FIFO fills up)
    always @* begin
        fifo_wr   = (state == S_STREAM) && !fifo_full;
        fifo_data = {(bi == flen - 7'd1), (is_arp ? arp_byte : tcp_byte)};
    end

    // one's-complement fold helper
    function [15:0] fold;
        input [31:0] a;
        reg   [31:0] t;
        begin
            t    = {16'd0, a[15:0]} + {16'd0, a[31:16]};
            t    = {16'd0, t[15:0]} + {16'd0, t[31:16]};
            fold = t[15:0];
        end
    endfunction

    always @(posedge clk) begin
        arp_tx_ack <= 1'b0;
        tcp_tx_ack <= 1'b0;
        if (rst) begin
            state <= S_IDLE; is_arp <= 1'b0;
            r_reply <= 1'b0; r_tha <= 48'd0; r_dmac <= 48'd0; r_tpa <= 32'd0;
            r_flags <= 8'd0; r_seq <= 32'd0; r_ack <= 32'd0; r_len <= 7'd0; r_sport <= 16'd0;
            ip_id <= 16'd1;
            wi <= 5'd0; pi <= 7'd0; pv_a <= 1'b0; pv_b <= 1'b0; pq_a <= 6'd0; pq_b <= 6'd0;
            ip_acc <= 32'd0; tcp_acc <= 32'd0; ip_csum <= 16'd0; tcp_csum <= 16'd0;
            bi <= 7'd0; flen <= 7'd60; pl_addr <= 6'd0;
        end else begin
            case (state)
            S_IDLE: begin
                bi <= 7'd0;
                if (arp_tx_req) begin
                    arp_tx_ack <= 1'b1;
                    is_arp     <= 1'b1;
                    r_reply    <= arp_tx_is_reply;
                    r_tha      <= arp_tx_is_reply ? arp_tx_tha : 48'd0;
                    r_tpa      <= arp_tx_tpa;
                    r_dmac     <= arp_tx_is_reply ? arp_tx_tha : 48'hFFFF_FFFF_FFFF;
                    flen       <= 7'd60;
                    state      <= S_STREAM;
                end else if (tcp_tx_req) begin
                    tcp_tx_ack <= 1'b1;
                    is_arp     <= 1'b0;
                    r_dmac     <= peer_mac;
                    r_flags    <= tcp_tx_flags;
                    r_seq      <= tcp_tx_seq;
                    r_ack      <= tcp_tx_ack_num;
                    r_len      <= (tcp_tx_len > 7'd64) ? 7'd64 : tcp_tx_len;
                    r_sport    <= cur_local_port;
                    flen       <= (tcp_tx_len > 7'd6) ? (7'd54 + tcp_tx_len) : 7'd60;
                    wi         <= 5'd0;
                    ip_acc     <= 32'd0;
                    tcp_acc    <= 32'd0;
                    state      <= S_SUM_HDR;
                end
            end

            S_SUM_HDR: begin
                ip_acc  <= ip_acc  + {16'd0, ip_word};
                tcp_acc <= tcp_acc + {16'd0, tcp_word};
                wi      <= wi + 5'd1;
                if (wi == 5'd15) begin
                    pi      <= 7'd0;
                    pv_a    <= 1'b0;
                    pv_b    <= 1'b0;
                    pl_addr <= 6'd0;
                    state   <= (r_len == 7'd0) ? S_FOLD1 : S_SUM_PL;
                end
            end

            S_SUM_PL: begin
                // issue side
                if (pi < r_len) begin
                    pl_addr <= pi[5:0];
                    pq_a    <= pi[5:0];
                    pv_a    <= 1'b1;
                    pi      <= pi + 7'd1;
                end else begin
                    pv_a <= 1'b0;
                end
                pv_b <= pv_a;
                pq_b <= pq_a;
                // receive side (even byte = high half of a 16-bit word)
                if (pv_b) begin
                    pbuf[pq_b] <= pl_data;
                    tcp_acc    <= tcp_acc + (pq_b[0] ? {24'd0, pl_data} : {16'd0, pl_data, 8'd0});
                    if ({1'b0, pq_b} == r_len - 7'd1) state <= S_FOLD1;
                end
            end

            S_FOLD1: begin
                ip_csum  <= ~fold(ip_acc);
                tcp_csum <= ~fold(tcp_acc);
                state    <= S_STREAM;
            end

            S_STREAM: begin
                if (fifo_wr) begin
                    if (bi == flen - 7'd1) begin
                        state <= S_IDLE;
                        if (!is_arp) ip_id <= ip_id + 16'd1;
                    end else begin
                        bi <= bi + 7'd1;
                    end
                end
            end

            default: state <= S_IDLE;
            endcase
        end
    end
endmodule
`default_nettype wire
