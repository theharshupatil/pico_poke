`timescale 1ns/1ps
`default_nettype none
// Test wrapper: TX path (200 MHz -> async_fifo -> mii_tx) and RX path
// (mii_rx -> async_fifo -> 200 MHz), driven/checked from cocotb.
module mii_loop_tb (
    input  wire       clk, rst,                 // 200 MHz side
    input  wire       tx_clk, rx_clk,           // PHY clocks
    // TX FIFO write side
    input  wire       tx_wr,
    input  wire [8:0] tx_wdata,
    output wire       tx_full,
    // MII TX pins
    output wire [3:0] txd,
    output wire       tx_en,
    output wire       underrun,
    // MII RX pins
    input  wire [3:0] rxd,
    input  wire       rx_dv,
    input  wire       rx_er,
    // RX FIFO read side
    input  wire       rx_rd,
    output wire [9:0] rx_rdata,
    output wire       rx_empty
);
    wire [8:0] t_rdata; wire t_empty, t_rd;
    wire [9:0] r_wdata; wire r_wr, r_full;
    async_fifo #(.WIDTH(9), .ADDR_W(8)) u_tf (
        .wclk(clk), .wrst(rst), .wr_en(tx_wr), .wdata(tx_wdata), .full(tx_full),
        .rclk(tx_clk), .rrst(rst), .rd_en(t_rd), .rdata(t_rdata), .empty(t_empty));
    mii_tx u_tx (.tx_clk(tx_clk), .rst(rst), .fifo_data(t_rdata), .fifo_empty(t_empty),
        .fifo_rd(t_rd), .txd(txd), .tx_en(tx_en), .underrun(underrun));
    mii_rx u_rx (.rx_clk(rx_clk), .rst(rst), .rxd(rxd), .rx_dv(rx_dv), .rx_er(rx_er),
        .fifo_data(r_wdata), .fifo_wr(r_wr), .fifo_full(r_full));
    async_fifo #(.WIDTH(10), .ADDR_W(8)) u_rf (
        .wclk(rx_clk), .wrst(rst), .wr_en(r_wr), .wdata(r_wdata), .full(r_full),
        .rclk(clk), .rrst(rst), .rd_en(rx_rd), .rdata(rx_rdata), .empty(rx_empty));
endmodule
`default_nettype wire
