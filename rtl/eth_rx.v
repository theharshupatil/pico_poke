`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// eth_rx.v  -  parse received frames into ARP / TCP events     (200 MHz)
//
// Reads {bad, last, byte} words from the RX FIFO (FWFT), one byte every
// 2 cycles (far faster than the 12.5 MB/s that arrive). Fields are captured by
// byte position. At the LAST byte, if the frame is good and passes every
// filter, exactly one event pulse is produced:
//   arp_valid : ARP request for LOCAL_IP, or ARP from PEER_IP (reply/request)
//   tcp_valid : TCP segment PEER_IP:PEER_PORT -> LOCAL_IP:cur_local_port
// Everything else is silently ignored.
// =============================================================================
module eth_rx #(
    parameter [47:0] LOCAL_MAC = 48'h02_00_00_00_00_01,
    parameter [31:0] LOCAL_IP  = 32'hC0A8_89D2,   // 192.168.137.210
    parameter [31:0] PEER_IP   = 32'hC0A8_8932,   // 192.168.137.50
    parameter [15:0] PEER_PORT = 16'd23
)(
    input  wire        clk,
    input  wire        rst,
    // from RX async_fifo (read side, FWFT)
    input  wire [9:0]  fifo_data,       // {bad, last, byte}
    input  wire        fifo_empty,
    output reg         fifo_rd,
    input  wire [15:0] cur_local_port,  // from tcp_client
    // ARP -> arp_unit
    output reg         arp_valid,
    output reg         arp_is_request,  // 1 = request for us, 0 = reply from peer
    output reg  [47:0] arp_sha,
    output reg  [31:0] arp_spa,
    // TCP -> tcp_client
    output reg         tcp_valid,
    output reg  [7:0]  tcp_flags,
    output reg  [31:0] tcp_seq,
    output reg  [31:0] tcp_ack,
    output reg  [15:0] tcp_len,
    // debug: payload bytes (may belong to a frame later found bad)
    output reg  [7:0]  rx_pl_data,
    output reg         rx_pl_valid
);
    wire [7:0] b    = fifo_data[7:0];
    wire       last = fifo_data[8];
    wire       bad  = fifo_data[9];
    wire       take = !fifo_empty && !fifo_rd;   // registered pop: every 2nd cycle

    reg [15:0] idx;                // byte position in the frame
    // captured fields
    reg [47:0] f_dst;
    reg [15:0] f_type;
    // ARP
    reg [15:0] a_htype, a_ptype, a_oper;
    reg [7:0]  a_hlen, a_plen;
    reg [47:0] a_sha;
    reg [31:0] a_spa, a_tpa;
    // IPv4
    reg [7:0]  i_verihl, i_proto;
    reg [15:0] i_len, i_frag;
    reg [31:0] i_src, i_dst;
    // TCP
    reg [15:0] t_sport, t_dport;
    reg [31:0] t_seq, t_ack;
    reg [3:0]  t_doff;
    reg [7:0]  t_flags;

    // payload window: [34 + 4*doff, 14 + i_len)
    wire [15:0] pl_start = 16'd34 + {10'd0, t_doff, 2'b00};
    wire [15:0] pl_end   = 16'd14 + i_len;

    // ---------- filters (evaluated at the last byte) ----------
    wire mac_ok  = (f_dst == LOCAL_MAC) || (f_dst == 48'hFFFF_FFFF_FFFF);
    wire arp_fmt = (f_type == 16'h0806) && (a_htype == 16'h0001) &&
                   (a_ptype == 16'h0800) && (a_hlen == 8'd6) && (a_plen == 8'd4);
    wire arp_req_us   = arp_fmt && (a_oper == 16'd1) && (a_tpa == LOCAL_IP);
    wire arp_from_peer= arp_fmt && (a_spa == PEER_IP) &&
                        ((a_oper == 16'd2) || (a_oper == 16'd1));
    wire tcp_ok  = (f_type == 16'h0800) && (i_verihl == 8'h45) &&
                   ((i_frag & 16'h3FFF) == 16'h0000) && (i_proto == 8'd6) &&
                   (i_src == PEER_IP) && (i_dst == LOCAL_IP) &&
                   (t_sport == PEER_PORT) && (t_dport == cur_local_port) &&
                   (t_doff >= 4'd5) &&
                   (i_len >= (16'd20 + {10'd0, t_doff, 2'b00})) &&
                   ((idx + 16'd1) >= (16'd14 + i_len));    // frame holds the whole packet

    always @(posedge clk) begin
        fifo_rd     <= 1'b0;
        arp_valid   <= 1'b0;
        tcp_valid   <= 1'b0;
        rx_pl_valid <= 1'b0;
        if (rst) begin
            idx <= 16'd0;
            f_dst <= 48'd0; f_type <= 16'd0;
            a_htype <= 16'd0; a_ptype <= 16'd0; a_oper <= 16'd0;
            a_hlen <= 8'd0; a_plen <= 8'd0; a_sha <= 48'd0; a_spa <= 32'd0; a_tpa <= 32'd0;
            i_verihl <= 8'd0; i_proto <= 8'd0; i_len <= 16'd0; i_frag <= 16'd0;
            i_src <= 32'd0; i_dst <= 32'd0;
            t_sport <= 16'd0; t_dport <= 16'd0; t_seq <= 32'd0; t_ack <= 32'd0;
            t_doff <= 4'd0; t_flags <= 8'd0;
            arp_is_request <= 1'b0; arp_sha <= 48'd0; arp_spa <= 32'd0;
            tcp_flags <= 8'd0; tcp_seq <= 32'd0; tcp_ack <= 32'd0; tcp_len <= 16'd0;
            rx_pl_data <= 8'd0;
        end else if (take) begin
            fifo_rd <= 1'b1;
            // ---- capture by position ----
            case (idx)
                16'd0:  f_dst[47:40] <= b;  16'd1:  f_dst[39:32] <= b;
                16'd2:  f_dst[31:24] <= b;  16'd3:  f_dst[23:16] <= b;
                16'd4:  f_dst[15:8]  <= b;  16'd5:  f_dst[7:0]   <= b;
                16'd12: f_type[15:8] <= b;  16'd13: f_type[7:0]  <= b;
                default: ;
            endcase
            if (f_type == 16'h0806 || idx < 16'd14) begin      // ARP layout
                case (idx)
                    16'd14: a_htype[15:8] <= b; 16'd15: a_htype[7:0] <= b;
                    16'd16: a_ptype[15:8] <= b; 16'd17: a_ptype[7:0] <= b;
                    16'd18: a_hlen <= b;        16'd19: a_plen <= b;
                    16'd20: a_oper[15:8] <= b;  16'd21: a_oper[7:0] <= b;
                    16'd22: a_sha[47:40] <= b;  16'd23: a_sha[39:32] <= b;
                    16'd24: a_sha[31:24] <= b;  16'd25: a_sha[23:16] <= b;
                    16'd26: a_sha[15:8]  <= b;  16'd27: a_sha[7:0]   <= b;
                    16'd28: a_spa[31:24] <= b;  16'd29: a_spa[23:16] <= b;
                    16'd30: a_spa[15:8]  <= b;  16'd31: a_spa[7:0]   <= b;
                    16'd38: a_tpa[31:24] <= b;  16'd39: a_tpa[23:16] <= b;
                    16'd40: a_tpa[15:8]  <= b;  16'd41: a_tpa[7:0]   <= b;
                    default: ;
                endcase
            end
            if (f_type == 16'h0800) begin                       // IPv4 + TCP layout
                case (idx)
                    16'd14: i_verihl <= b;
                    16'd16: i_len[15:8] <= b;   16'd17: i_len[7:0] <= b;
                    16'd20: i_frag[15:8] <= b;  16'd21: i_frag[7:0] <= b;
                    16'd23: i_proto <= b;
                    16'd26: i_src[31:24] <= b;  16'd27: i_src[23:16] <= b;
                    16'd28: i_src[15:8]  <= b;  16'd29: i_src[7:0]   <= b;
                    16'd30: i_dst[31:24] <= b;  16'd31: i_dst[23:16] <= b;
                    16'd32: i_dst[15:8]  <= b;  16'd33: i_dst[7:0]   <= b;
                    16'd34: t_sport[15:8] <= b; 16'd35: t_sport[7:0] <= b;
                    16'd36: t_dport[15:8] <= b; 16'd37: t_dport[7:0] <= b;
                    16'd38: t_seq[31:24] <= b;  16'd39: t_seq[23:16] <= b;
                    16'd40: t_seq[15:8]  <= b;  16'd41: t_seq[7:0]   <= b;
                    16'd42: t_ack[31:24] <= b;  16'd43: t_ack[23:16] <= b;
                    16'd44: t_ack[15:8]  <= b;  16'd45: t_ack[7:0]   <= b;
                    16'd46: t_doff  <= b[7:4];
                    16'd47: t_flags <= b;
                    default: ;
                endcase
                // debug payload stream
                if (idx > 16'd46 && idx >= pl_start && idx < pl_end) begin
                    rx_pl_data  <= b;
                    rx_pl_valid <= 1'b1;
                end
            end

            if (last) begin
                idx <= 16'd0;
                f_type <= 16'd0;
                if (!bad && mac_ok) begin
                    if (arp_req_us || arp_from_peer) begin
                        arp_valid      <= 1'b1;
                        arp_is_request <= (a_oper == 16'd1);
                        arp_sha        <= a_sha;
                        arp_spa        <= a_spa;
                    end else if (tcp_ok) begin
                        tcp_valid <= 1'b1;
                        tcp_flags <= t_flags;
                        tcp_seq   <= t_seq;
                        tcp_ack   <= t_ack;
                        tcp_len   <= i_len - 16'd20 - {10'd0, t_doff, 2'b00};
                    end
                end
            end else begin
                idx <= idx + 16'd1;
            end
        end
    end
endmodule
`default_nettype wire
