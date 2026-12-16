`timescale 1ns/1ps
`default_nettype none
// Test wrapper: eth_tx -> async_fifo -> mii_tx, with the golden-frame addresses.
module ethtx_tb (
    input  wire        clk, rst, tx_clk,
    input  wire [47:0] peer_mac,
    input  wire        arp_tx_req, arp_tx_is_reply,
    input  wire [47:0] arp_tx_tha,
    input  wire [31:0] arp_tx_tpa,
    output wire        arp_tx_ack,
    input  wire        tcp_tx_req,
    input  wire [7:0]  tcp_tx_flags,
    input  wire [31:0] tcp_tx_seq, tcp_tx_ack_num,
    input  wire [6:0]  tcp_tx_len,
    input  wire [15:0] cur_local_port,
    output wire        tcp_tx_ack,
    output wire [5:0]  pl_addr,
    input  wire [7:0]  pl_data,
    output wire [3:0]  txd,
    output wire        tx_en
);
    wire [8:0] wdata, rdata; wire wr, full, rd, empty;
    eth_tx #(.LOCAL_MAC(48'h020000000001), .LOCAL_IP(32'hC0A8000A),
             .PEER_IP(32'hC0A80014), .PEER_PORT(16'd23), .TCP_WINDOW(16'd1024)) u_tx (
        .clk(clk), .rst(rst), .peer_mac(peer_mac),
        .arp_tx_req(arp_tx_req), .arp_tx_is_reply(arp_tx_is_reply), .arp_tx_tha(arp_tx_tha),
        .arp_tx_tpa(arp_tx_tpa), .arp_tx_ack(arp_tx_ack),
        .tcp_tx_req(tcp_tx_req), .tcp_tx_flags(tcp_tx_flags), .tcp_tx_seq(tcp_tx_seq),
        .tcp_tx_ack_num(tcp_tx_ack_num), .tcp_tx_len(tcp_tx_len), .cur_local_port(cur_local_port),
        .tcp_tx_ack(tcp_tx_ack), .pl_addr(pl_addr), .pl_data(pl_data),
        .fifo_data(wdata), .fifo_wr(wr), .fifo_full(full));
    async_fifo #(.WIDTH(9), .ADDR_W(8)) u_f (
        .wclk(clk), .wrst(rst), .wr_en(wr), .wdata(wdata), .full(full),
        .rclk(tx_clk), .rrst(rst), .rd_en(rd), .rdata(rdata), .empty(empty));
    /* verilator lint_off PINCONNECTEMPTY */
    mii_tx u_m (.tx_clk(tx_clk), .rst(rst), .fifo_data(rdata), .fifo_empty(empty),
        .fifo_rd(rd), .txd(txd), .tx_en(tx_en), .underrun());
    /* verilator lint_on PINCONNECTEMPTY */
endmodule
`default_nettype wire
