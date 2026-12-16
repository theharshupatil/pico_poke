`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// arp_unit.v  -  learn the 8742's MAC, answer "who has LOCAL_IP?"   (200 MHz)
//
// - After reset: ARP request for PEER_IP, repeated every ARP_RETRY_CYCLES
//   until the peer's MAC is known (from its reply, or from any ARP it sends).
// - Every ARP request for our IP gets a reply (one pending reply slot; a second
//   request arriving while one is queued is dropped - the asker retries).
// - Replies have priority over our own requests on the single TX port.
// =============================================================================
module arp_unit #(
    parameter [31:0]  PEER_IP          = 32'hC0A8_8932,
    parameter integer ARP_RETRY_CYCLES = 200_000_000    // 1 s
)(
    input  wire        clk,
    input  wire        rst,
    // from eth_rx
    input  wire        arp_valid,
    input  wire        arp_is_request,
    input  wire [47:0] arp_sha,
    input  wire [31:0] arp_spa,
    // result
    output reg  [47:0] peer_mac,
    output reg         peer_mac_ok,
    // TX request to eth_tx
    output reg         arp_tx_req,      // held until arp_tx_ack
    output reg         arp_tx_is_reply,
    output reg  [47:0] arp_tx_tha,
    output reg  [31:0] arp_tx_tpa,
    input  wire        arp_tx_ack
);
    localparam integer TW = $clog2(ARP_RETRY_CYCLES + 1);
    localparam integer RETRY_LAST_I = ARP_RETRY_CYCLES - 1;
    localparam [TW-1:0] RETRY_LAST  = RETRY_LAST_I[TW-1:0];

    reg [TW-1:0] timer;
    reg          req_pending;          // our own request wants to go out
    reg          rep_pending;          // a reply wants to go out
    reg [47:0]   rep_tha;
    reg [31:0]   rep_tpa;

    always @(posedge clk) begin
        if (rst) begin
            peer_mac        <= 48'd0;
            peer_mac_ok     <= 1'b0;
            arp_tx_req      <= 1'b0;
            arp_tx_is_reply <= 1'b0;
            arp_tx_tha      <= 48'd0;
            arp_tx_tpa      <= 32'd0;
            timer           <= {TW{1'b0}};
            req_pending     <= 1'b1;          // ask right away
            rep_pending     <= 1'b0;
            rep_tha         <= 48'd0;
            rep_tpa         <= 32'd0;
        end else begin
            // ---- learn / queue from received ARP ----
            if (arp_valid) begin
                if (arp_spa == PEER_IP) begin
                    peer_mac    <= arp_sha;
                    peer_mac_ok <= 1'b1;
                end
                if (arp_is_request && !rep_pending) begin
                    rep_pending <= 1'b1;
                    rep_tha     <= arp_sha;
                    rep_tpa     <= arp_spa;
                end
            end

            // ---- retry timer for our own request ----
            if (!peer_mac_ok) begin
                if (timer == RETRY_LAST) begin
                    timer       <= {TW{1'b0}};
                    req_pending <= 1'b1;
                end else begin
                    timer <= timer + 1'b1;
                end
            end else begin
                req_pending <= 1'b0;
            end

            // ---- single TX port, replies first ----
            if (arp_tx_req) begin
                if (arp_tx_ack) arp_tx_req <= 1'b0;
            end else if (rep_pending) begin
                arp_tx_req      <= 1'b1;
                arp_tx_is_reply <= 1'b1;
                arp_tx_tha      <= rep_tha;
                arp_tx_tpa      <= rep_tpa;
                rep_pending     <= 1'b0;
            end else if (req_pending && !peer_mac_ok) begin
                arp_tx_req      <= 1'b1;
                arp_tx_is_reply <= 1'b0;
                arp_tx_tha      <= 48'd0;
                arp_tx_tpa      <= PEER_IP;
                req_pending     <= 1'b0;
            end
        end
    end
endmodule
`default_nettype wire
