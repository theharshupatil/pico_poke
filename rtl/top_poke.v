`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// top_poke.v  -  KC705: pushbuttons -> TCP over Ethernet -> Newport 8742
//
//  SW6/SW3 = H +/- (Motor A, master motor 1)   SW4/SW2 = V +/- (Motor A',
//  slave address 1, motor 1)   SW5 = abort (AB, stops all motors)
//
//  LEDs: led[0] TCP connected   led[1] alive blink   led[2] command busy
//        led[3] 8742 MAC known  led[4] positions invalid (after abort)
//  Debug UART (K24, 115200 8N1): ARP OK / S=n / OK / FAIL / AB lines
//
//  Clock domains: clk (200 MHz SYSCLK) for everything except mii_rx
//  (PHY RX_CLK) and mii_tx (PHY TX_CLK); two async_fifos cross between them.
// =============================================================================
module top_poke #(
    // board / timing
    parameter integer RST_CYCLES      = 200_000,       // 1 ms power-on reset
    parameter integer PHY_RST_CYCLES  = 4_000_000,     // 20 ms PHY reset low
    parameter integer PHY_WAKE_CYCLES = 1_000_000,     // 5 ms before MDIO / traffic
    parameter integer MDIO_EN         = 1,             // 1 = run mdio_init (100 Mb/s only)
    parameter integer MDC_DIV         = 40,
    parameter integer DEBOUNCE_CYCLES = 2_000_000,     // 10 ms
    parameter integer ALIVE_CYCLES    = 100_000_000,   // 0.5 s
    parameter integer JOG_STEPS       = 1,
    parameter integer CLKS_PER_BIT    = 1736,          // debug UART 115200
    // network
    parameter [47:0]  LOCAL_MAC       = 48'h02_00_00_00_00_01,
    parameter [31:0]  LOCAL_IP        = 32'hC0A8_89D2, // 192.168.137.210
    parameter [31:0]  PEER_IP         = 32'hC0A8_8932, // 192.168.137.50
    parameter [15:0]  PEER_PORT       = 16'd23,
    parameter [15:0]  LOCAL_PORT_BASE = 16'd50000,
    parameter [15:0]  TCP_WINDOW      = 16'd1024,
    parameter integer ARP_RETRY_CYCLES     = 200_000_000,
    parameter integer CONNECT_RETRY_CYCLES = 200_000_000,
    parameter integer RTO_CYCLES           = 40_000_000,
    parameter integer MAX_RETRIES          = 5,
    parameter integer BACKOFF_CYCLES       = 200_000_000,
    // motors
    parameter integer H_A_ADDR = 0, H_A_CH = 1, H_A_INV = 0,
    parameter integer H_B_EN   = 0, H_B_ADDR = 0, H_B_CH = 2, H_B_INV = 0,
    parameter integer V_A_ADDR = 0, V_A_CH = 2, V_A_INV = 0,   // V = master, motor 2 (both motors on one 8742)
    parameter integer V_B_EN   = 0, V_B_ADDR = 1, V_B_CH = 2, V_B_INV = 0,
    parameter integer TERM_CRLF       = 1,
    parameter integer LINE_GAP_CYCLES = 2_000_000,     // 10 ms
    parameter integer POS_LIMIT       = 5000
)(
    input  wire       sysclk_p, sysclk_n,
    input  wire       sw6_w, sw3_e, sw4_s, sw2_n, sw5_c,
    input  wire       phy_rx_clk,
    input  wire       phy_rx_dv,
    input  wire       phy_rx_er,
    input  wire [3:0] phy_rxd,
    input  wire       phy_tx_clk,
    output wire       phy_tx_en,
    output wire       phy_tx_er,
    output wire [3:0] phy_txd,
    output wire       phy_reset_n,
    output wire       phy_mdc,
    inout  wire       phy_mdio,
    output wire       uart_tx,
    output wire [4:0] led
);
    // ------------------------------------------------------------------ clock
    wire clk;
    IBUFDS u_ibuf (.O(clk), .I(sysclk_p), .IB(sysclk_n));

    // ------------------------------------------------- power-on + PHY reset
    localparam integer SW = $clog2(PHY_RST_CYCLES + PHY_WAKE_CYCLES + RST_CYCLES + 2);
    reg [SW-1:0] seq_cnt = {SW{1'b0}};
    reg          rst = 1'b1;
    reg          phy_rst_n_r = 1'b0;
    reg          wake_done = 1'b0;
    localparam integer T_RST  = RST_CYCLES;
    localparam integer T_PHY  = RST_CYCLES + PHY_RST_CYCLES;
    localparam integer T_WAKE = RST_CYCLES + PHY_RST_CYCLES + PHY_WAKE_CYCLES;
    always @(posedge clk) begin
        if (!wake_done) seq_cnt <= seq_cnt + 1'b1;
        if (seq_cnt == T_RST[SW-1:0])  rst <= 1'b0;
        if (seq_cnt == T_PHY[SW-1:0])  phy_rst_n_r <= 1'b1;
        if (seq_cnt == T_WAKE[SW-1:0]) wake_done <= 1'b1;
    end
    assign phy_reset_n = phy_rst_n_r;

    reg  wake_q = 1'b0;
    always @(posedge clk) wake_q <= wake_done;
    wire mdio_start = wake_done && !wake_q;
    wire mdio_done;

    generate if (MDIO_EN != 0) begin : g_mdio
        mdio_init #(.MDC_DIV(MDC_DIV)) u_mdio (
            .clk(clk), .rst(rst), .start(mdio_start),
            .mdc(phy_mdc), .mdio(phy_mdio), .done(mdio_done));
    end else begin : g_nomdio
        assign phy_mdc   = 1'b0;
        assign phy_mdio  = 1'bz;
        assign mdio_done = wake_done;
    end endgenerate

    // the whole network side stays in reset until the PHY is ready
    wire net_rst = rst | ~mdio_done;

    // reset synchronizers into the PHY clock domains
    (* ASYNC_REG = "TRUE" *) reg [1:0] rxr = 2'b11, txr = 2'b11;
    always @(posedge phy_rx_clk) rxr <= {rxr[0], net_rst};
    always @(posedge phy_tx_clk) txr <= {txr[0], net_rst};
    wire rx_rst = rxr[1];
    wire tx_rst = txr[1];

    // ---------------------------------------------------------------- buttons
    wire r_rise, l_rise, u_rise, d_rise, a_rise;
    /* verilator lint_off PINCONNECTEMPTY */
    sync_debounce #(.DEBOUNCE_CYCLES(DEBOUNCE_CYCLES)) u_db_r (.clk(clk), .rst(rst), .btn_in(sw6_w), .btn_out(), .rise(r_rise));
    sync_debounce #(.DEBOUNCE_CYCLES(DEBOUNCE_CYCLES)) u_db_l (.clk(clk), .rst(rst), .btn_in(sw3_e), .btn_out(), .rise(l_rise));
    sync_debounce #(.DEBOUNCE_CYCLES(DEBOUNCE_CYCLES)) u_db_u (.clk(clk), .rst(rst), .btn_in(sw4_s), .btn_out(), .rise(u_rise));
    sync_debounce #(.DEBOUNCE_CYCLES(DEBOUNCE_CYCLES)) u_db_d (.clk(clk), .rst(rst), .btn_in(sw2_n), .btn_out(), .rise(d_rise));
    sync_debounce #(.DEBOUNCE_CYCLES(DEBOUNCE_CYCLES)) u_db_a (.clk(clk), .rst(rst), .btn_in(sw5_c), .btn_out(), .rise(a_rise));
    /* verilator lint_on PINCONNECTEMPTY */

    // ------------------------------------------------------ request + command
    wire        busy, req_valid, req_dir, abort_req;
    wire [1:0]  req_axis;
    wire [15:0] req_steps;
    btn_to_req #(.JOG_STEPS(JOG_STEPS)) u_req (
        .clk(clk), .rst(rst),
        .right_rise(r_rise), .left_rise(l_rise), .up_rise(u_rise), .down_rise(d_rise),
        .abort_rise(a_rise), .busy(busy),
        .req_valid(req_valid), .req_axis(req_axis), .req_dir(req_dir),
        .req_steps(req_steps), .abort_req(abort_req));

    wire        cmd_done, req_rej, cmd_err, pos_valid;
    wire        link_ok, line_valid, line_last, line_ready, send_ok, send_fail;
    wire [7:0]  line_data;
    pico_cmd #(
        .H_A_ADDR(H_A_ADDR), .H_A_CH(H_A_CH), .H_A_INV(H_A_INV),
        .H_B_EN(H_B_EN), .H_B_ADDR(H_B_ADDR), .H_B_CH(H_B_CH), .H_B_INV(H_B_INV),
        .V_A_ADDR(V_A_ADDR), .V_A_CH(V_A_CH), .V_A_INV(V_A_INV),
        .V_B_EN(V_B_EN), .V_B_ADDR(V_B_ADDR), .V_B_CH(V_B_CH), .V_B_INV(V_B_INV),
        .TERM_CRLF(TERM_CRLF), .LINE_GAP_CYCLES(LINE_GAP_CYCLES), .POS_LIMIT(POS_LIMIT)
    ) u_cmd (
        .clk(clk), .rst(net_rst),
        .req_valid(req_valid), .req_axis(req_axis), .req_dir(req_dir), .req_steps(req_steps),
        .abort_req(abort_req), .busy(busy), .done(cmd_done), .req_rej(req_rej),
        .err(cmd_err), .pos_valid(pos_valid),
        .link_ok(link_ok), .line_data(line_data), .line_valid(line_valid),
        .line_last(line_last), .line_ready(line_ready),
        .send_ok(send_ok), .send_fail(send_fail));

    // ----------------------------------------------------------------- network
    // RX: PHY -> mii_rx -> FIFO -> eth_rx
    wire [9:0]  rxf_wdata, rxf_rdata;
    wire        rxf_wr, rxf_full, rxf_rd, rxf_empty;
    mii_rx u_mii_rx (
        .rx_clk(phy_rx_clk), .rst(rx_rst),
        .rxd(phy_rxd), .rx_dv(phy_rx_dv), .rx_er(phy_rx_er),
        .fifo_data(rxf_wdata), .fifo_wr(rxf_wr), .fifo_full(rxf_full));
    async_fifo #(.WIDTH(10), .ADDR_W(8)) u_rxf (
        .wclk(phy_rx_clk), .wrst(rx_rst), .wr_en(rxf_wr), .wdata(rxf_wdata), .full(rxf_full),
        .rclk(clk), .rrst(net_rst), .rd_en(rxf_rd), .rdata(rxf_rdata), .empty(rxf_empty));

    wire        arp_valid, arp_is_request, tcp_valid;
    wire [47:0] arp_sha;
    wire [31:0] arp_spa, tcp_seq, tcp_ack;
    wire [7:0]  tcp_flags;
    wire [15:0] tcp_len, cur_local_port;
    /* verilator lint_off PINCONNECTEMPTY */
    eth_rx #(.LOCAL_MAC(LOCAL_MAC), .LOCAL_IP(LOCAL_IP), .PEER_IP(PEER_IP), .PEER_PORT(PEER_PORT)) u_eth_rx (
        .clk(clk), .rst(net_rst),
        .fifo_data(rxf_rdata), .fifo_empty(rxf_empty), .fifo_rd(rxf_rd),
        .cur_local_port(cur_local_port),
        .arp_valid(arp_valid), .arp_is_request(arp_is_request), .arp_sha(arp_sha), .arp_spa(arp_spa),
        .tcp_valid(tcp_valid), .tcp_flags(tcp_flags), .tcp_seq(tcp_seq), .tcp_ack(tcp_ack),
        .tcp_len(tcp_len), .rx_pl_data(), .rx_pl_valid());
    /* verilator lint_on PINCONNECTEMPTY */

    wire [47:0] peer_mac, arp_tx_tha;
    wire [31:0] arp_tx_tpa;
    wire        peer_mac_ok, arp_tx_req, arp_tx_is_reply, arp_tx_ack;
    arp_unit #(.PEER_IP(PEER_IP), .ARP_RETRY_CYCLES(ARP_RETRY_CYCLES)) u_arp (
        .clk(clk), .rst(net_rst),
        .arp_valid(arp_valid), .arp_is_request(arp_is_request), .arp_sha(arp_sha), .arp_spa(arp_spa),
        .peer_mac(peer_mac), .peer_mac_ok(peer_mac_ok),
        .arp_tx_req(arp_tx_req), .arp_tx_is_reply(arp_tx_is_reply),
        .arp_tx_tha(arp_tx_tha), .arp_tx_tpa(arp_tx_tpa), .arp_tx_ack(arp_tx_ack));

    wire        tcp_tx_req, tcp_tx_ack;
    wire [7:0]  tcp_tx_flags, pl_data;
    wire [31:0] tcp_tx_seq, tcp_tx_ack_num;
    wire [6:0]  tcp_tx_len;
    wire [5:0]  pl_addr;
    wire [2:0]  tcp_state;
    tcp_client #(
        .LOCAL_PORT_BASE(LOCAL_PORT_BASE), .CONNECT_RETRY_CYCLES(CONNECT_RETRY_CYCLES),
        .RTO_CYCLES(RTO_CYCLES), .MAX_RETRIES(MAX_RETRIES), .BACKOFF_CYCLES(BACKOFF_CYCLES)
    ) u_tcp (
        .clk(clk), .rst(net_rst), .peer_mac_ok(peer_mac_ok),
        .line_data(line_data), .line_valid(line_valid), .line_last(line_last),
        .line_ready(line_ready), .send_ok(send_ok), .send_fail(send_fail), .link_ok(link_ok),
        .tcp_valid(tcp_valid), .tcp_flags(tcp_flags), .tcp_seq(tcp_seq), .tcp_ack(tcp_ack),
        .tcp_len(tcp_len), .cur_local_port(cur_local_port),
        .tcp_tx_req(tcp_tx_req), .tcp_tx_flags(tcp_tx_flags), .tcp_tx_seq(tcp_tx_seq),
        .tcp_tx_ack_num(tcp_tx_ack_num), .tcp_tx_len(tcp_tx_len), .tcp_tx_ack(tcp_tx_ack),
        .pl_addr(pl_addr), .pl_data(pl_data), .state(tcp_state));

    // TX: eth_tx -> FIFO -> mii_tx -> PHY
    wire [8:0]  txf_wdata, txf_rdata;
    wire        txf_wr, txf_full, txf_rd, txf_empty;
    eth_tx #(.LOCAL_MAC(LOCAL_MAC), .LOCAL_IP(LOCAL_IP), .PEER_IP(PEER_IP),
             .PEER_PORT(PEER_PORT), .TCP_WINDOW(TCP_WINDOW)) u_eth_tx (
        .clk(clk), .rst(net_rst), .peer_mac(peer_mac),
        .arp_tx_req(arp_tx_req), .arp_tx_is_reply(arp_tx_is_reply),
        .arp_tx_tha(arp_tx_tha), .arp_tx_tpa(arp_tx_tpa), .arp_tx_ack(arp_tx_ack),
        .tcp_tx_req(tcp_tx_req), .tcp_tx_flags(tcp_tx_flags), .tcp_tx_seq(tcp_tx_seq),
        .tcp_tx_ack_num(tcp_tx_ack_num), .tcp_tx_len(tcp_tx_len),
        .cur_local_port(cur_local_port), .tcp_tx_ack(tcp_tx_ack),
        .pl_addr(pl_addr), .pl_data(pl_data),
        .fifo_data(txf_wdata), .fifo_wr(txf_wr), .fifo_full(txf_full));
    async_fifo #(.WIDTH(9), .ADDR_W(8)) u_txf (
        .wclk(clk), .wrst(net_rst), .wr_en(txf_wr), .wdata(txf_wdata), .full(txf_full),
        .rclk(phy_tx_clk), .rrst(tx_rst), .rd_en(txf_rd), .rdata(txf_rdata), .empty(txf_empty));
    /* verilator lint_off PINCONNECTEMPTY */
    mii_tx u_mii_tx (
        .tx_clk(phy_tx_clk), .rst(tx_rst),
        .fifo_data(txf_rdata), .fifo_empty(txf_empty), .fifo_rd(txf_rd),
        .txd(phy_txd), .tx_en(phy_tx_en), .underrun());
    /* verilator lint_on PINCONNECTEMPTY */
    assign phy_tx_er = 1'b0;

    // --------------------------------------------------------------- debug UART
    wire [7:0] u_data;
    wire       u_start, u_busy;
    dbg_fmt u_dbg (
        .clk(clk), .rst(net_rst), .peer_mac_ok(peer_mac_ok), .tcp_state(tcp_state),
        .send_ok(send_ok), .send_fail(send_fail), .abort_req(abort_req),
        .tx_data(u_data), .tx_start(u_start), .tx_busy(u_busy));
    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_uart (
        .clk(clk), .rst(rst), .data(u_data), .start(u_start), .tx(uart_tx), .busy(u_busy));

    // ---------------------------------------------------------------- LEDs
    localparam integer AW = $clog2(ALIVE_CYCLES + 1);
    localparam integer AL_I = ALIVE_CYCLES - 1;
    localparam [AW-1:0] ALIVE_LAST = AL_I[AW-1:0];
    reg [AW-1:0] alive_cnt;
    reg          alive;
    always @(posedge clk) begin
        if (rst) begin
            alive_cnt <= {AW{1'b0}};
            alive     <= 1'b0;
        end else if (alive_cnt == ALIVE_LAST) begin
            alive_cnt <= {AW{1'b0}};
            alive     <= ~alive;
        end else begin
            alive_cnt <= alive_cnt + 1'b1;
        end
    end

    assign led = {~pos_valid, peer_mac_ok, busy, alive, link_ok};

    /* verilator lint_off UNUSEDSIGNAL */
    wire unused = cmd_done | req_rej | cmd_err;
    /* verilator lint_on UNUSEDSIGNAL */
endmodule
`default_nettype wire
