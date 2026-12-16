`timescale 1ns/1ps
`default_nettype none
// Test wrapper: the whole network stack (MII pins <-> line port), small timers.
module net_tb #(
    parameter integer ARP_RETRY_CYCLES     = 20000,   // 100 us
    parameter integer CONNECT_RETRY_CYCLES = 20000,
    parameter integer RTO_CYCLES           = 10000,   // 50 us
    parameter integer MAX_RETRIES          = 3,
    parameter integer BACKOFF_CYCLES       = 4000
)(
    input  wire       clk, rst, rx_clk, tx_clk,
    // MII
    input  wire [3:0] rxd,
    input  wire       rx_dv, rx_er,
    output wire [3:0] txd,
    output wire       tx_en,
    // app side
    input  wire [7:0] line_data,
    input  wire       line_valid, line_last,
    output wire       line_ready, send_ok, send_fail, link_ok,
    output wire       peer_mac_ok,
    output wire [2:0] tcp_state,
    output wire [15:0] cur_local_port
);
    localparam [47:0] MAC  = 48'h020000000001;
    localparam [31:0] LIP  = 32'hC0A8000A, PIP = 32'hC0A80014;
    localparam [15:0] PORT = 16'd23;

    wire [9:0] rxf_wdata, rxf_rdata; wire rxf_wr, rxf_full, rxf_rd, rxf_empty;
    mii_rx u_mii_rx (.rx_clk(rx_clk), .rst(rst), .rxd(rxd), .rx_dv(rx_dv), .rx_er(rx_er),
        .fifo_data(rxf_wdata), .fifo_wr(rxf_wr), .fifo_full(rxf_full));
    async_fifo #(.WIDTH(10), .ADDR_W(8)) u_rxf (
        .wclk(rx_clk), .wrst(rst), .wr_en(rxf_wr), .wdata(rxf_wdata), .full(rxf_full),
        .rclk(clk), .rrst(rst), .rd_en(rxf_rd), .rdata(rxf_rdata), .empty(rxf_empty));

    wire        arp_valid, arp_is_request, tcp_valid;
    wire [47:0] arp_sha;
    wire [31:0] arp_spa, tcp_seq, tcp_ack;
    wire [7:0]  tcp_flags;
    wire [15:0] tcp_len;
    /* verilator lint_off PINCONNECTEMPTY */
    eth_rx #(.LOCAL_MAC(MAC), .LOCAL_IP(LIP), .PEER_IP(PIP), .PEER_PORT(PORT)) u_eth_rx (
        .clk(clk), .rst(rst), .fifo_data(rxf_rdata), .fifo_empty(rxf_empty), .fifo_rd(rxf_rd),
        .cur_local_port(cur_local_port),
        .arp_valid(arp_valid), .arp_is_request(arp_is_request), .arp_sha(arp_sha), .arp_spa(arp_spa),
        .tcp_valid(tcp_valid), .tcp_flags(tcp_flags), .tcp_seq(tcp_seq), .tcp_ack(tcp_ack),
        .tcp_len(tcp_len), .rx_pl_data(), .rx_pl_valid());
    /* verilator lint_on PINCONNECTEMPTY */

    wire [47:0] peer_mac, arp_tx_tha; wire [31:0] arp_tx_tpa;
    wire arp_tx_req, arp_tx_is_reply, arp_tx_ack;
    arp_unit #(.PEER_IP(PIP), .ARP_RETRY_CYCLES(ARP_RETRY_CYCLES)) u_arp (
        .clk(clk), .rst(rst),
        .arp_valid(arp_valid), .arp_is_request(arp_is_request), .arp_sha(arp_sha), .arp_spa(arp_spa),
        .peer_mac(peer_mac), .peer_mac_ok(peer_mac_ok),
        .arp_tx_req(arp_tx_req), .arp_tx_is_reply(arp_tx_is_reply),
        .arp_tx_tha(arp_tx_tha), .arp_tx_tpa(arp_tx_tpa), .arp_tx_ack(arp_tx_ack));

    wire tcp_tx_req, tcp_tx_ack; wire [7:0] tcp_tx_flags, pl_data;
    wire [31:0] tcp_tx_seq, tcp_tx_ack_num; wire [6:0] tcp_tx_len; wire [5:0] pl_addr;
    tcp_client #(.LOCAL_PORT_BASE(16'd50000), .CONNECT_RETRY_CYCLES(CONNECT_RETRY_CYCLES),
                 .RTO_CYCLES(RTO_CYCLES), .MAX_RETRIES(MAX_RETRIES),
                 .BACKOFF_CYCLES(BACKOFF_CYCLES)) u_tcp (
        .clk(clk), .rst(rst), .peer_mac_ok(peer_mac_ok),
        .line_data(line_data), .line_valid(line_valid), .line_last(line_last),
        .line_ready(line_ready), .send_ok(send_ok), .send_fail(send_fail), .link_ok(link_ok),
        .tcp_valid(tcp_valid), .tcp_flags(tcp_flags), .tcp_seq(tcp_seq), .tcp_ack(tcp_ack),
        .tcp_len(tcp_len), .cur_local_port(cur_local_port),
        .tcp_tx_req(tcp_tx_req), .tcp_tx_flags(tcp_tx_flags), .tcp_tx_seq(tcp_tx_seq),
        .tcp_tx_ack_num(tcp_tx_ack_num), .tcp_tx_len(tcp_tx_len), .tcp_tx_ack(tcp_tx_ack),
        .pl_addr(pl_addr), .pl_data(pl_data), .state(tcp_state));

    wire [8:0] txf_wdata, txf_rdata; wire txf_wr, txf_full, txf_rd, txf_empty;
    eth_tx #(.LOCAL_MAC(MAC), .LOCAL_IP(LIP), .PEER_IP(PIP), .PEER_PORT(PORT),
             .TCP_WINDOW(16'd1024)) u_eth_tx (
        .clk(clk), .rst(rst), .peer_mac(peer_mac),
        .arp_tx_req(arp_tx_req), .arp_tx_is_reply(arp_tx_is_reply),
        .arp_tx_tha(arp_tx_tha), .arp_tx_tpa(arp_tx_tpa), .arp_tx_ack(arp_tx_ack),
        .tcp_tx_req(tcp_tx_req), .tcp_tx_flags(tcp_tx_flags), .tcp_tx_seq(tcp_tx_seq),
        .tcp_tx_ack_num(tcp_tx_ack_num), .tcp_tx_len(tcp_tx_len),
        .cur_local_port(cur_local_port), .tcp_tx_ack(tcp_tx_ack),
        .pl_addr(pl_addr), .pl_data(pl_data),
        .fifo_data(txf_wdata), .fifo_wr(txf_wr), .fifo_full(txf_full));
    async_fifo #(.WIDTH(9), .ADDR_W(8)) u_txf (
        .wclk(clk), .wrst(rst), .wr_en(txf_wr), .wdata(txf_wdata), .full(txf_full),
        .rclk(tx_clk), .rrst(rst), .rd_en(txf_rd), .rdata(txf_rdata), .empty(txf_empty));
    /* verilator lint_off PINCONNECTEMPTY */
    mii_tx u_mii_tx (.tx_clk(tx_clk), .rst(rst), .fifo_data(txf_rdata), .fifo_empty(txf_empty),
        .fifo_rd(txf_rd), .txd(txd), .tx_en(tx_en), .underrun());
    /* verilator lint_on PINCONNECTEMPTY */
endmodule
`default_nettype wire
