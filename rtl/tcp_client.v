`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// tcp_client.v  -  one TCP connection to the 8742, client side   (200 MHz)
//
// Deliberately small TCP:
//   - active open:  SYN -> SYN+ACK -> ACK  (SYN retried every CONNECT_RETRY)
//   - stop-and-wait: at most ONE unacknowledged data segment (one line)
//   - retransmit the same segment after RTO_CYCLES; after MAX_RETRIES give up:
//     send_fail, RST, back off, reconnect from a NEW local port
//   - every received data byte is ACKed at once (8742 banner, slave echoes,
//     query replies) and otherwise ignored
//   - peer RST or FIN -> drop the connection, back off, reconnect
// States: 0 CLOSED, 1 SYN_SENT, 2 ESTABLISHED, 3 WAIT_RETRY (back-off)
// =============================================================================
module tcp_client #(
    parameter [15:0]  LOCAL_PORT_BASE      = 16'd50000,
    parameter integer CONNECT_RETRY_CYCLES = 200_000_000,  // 1 s between SYNs
    parameter integer RTO_CYCLES           = 40_000_000,   // 200 ms
    parameter integer MAX_RETRIES          = 5,
    parameter integer BACKOFF_CYCLES       = 200_000_000   // 1 s
)(
    input  wire        clk,
    input  wire        rst,
    input  wire        peer_mac_ok,
    // app side (pico_cmd)
    input  wire [7:0]  line_data,
    input  wire        line_valid,
    input  wire        line_last,
    output reg         line_ready,
    output reg         send_ok,
    output reg         send_fail,
    output reg         link_ok,
    // from eth_rx
    input  wire        tcp_valid,
    input  wire [7:0]  tcp_flags,
    input  wire [31:0] tcp_seq,
    input  wire [31:0] tcp_ack,
    input  wire [15:0] tcp_len,
    output reg  [15:0] cur_local_port,
    // TX request to eth_tx
    output reg         tcp_tx_req,
    output reg  [7:0]  tcp_tx_flags,
    output reg  [31:0] tcp_tx_seq,
    output reg  [31:0] tcp_tx_ack_num,
    output reg  [6:0]  tcp_tx_len,
    input  wire        tcp_tx_ack,
    // payload read port (registered: data valid the cycle after pl_addr)
    input  wire [5:0]  pl_addr,
    output reg  [7:0]  pl_data,
    // debug
    output reg  [2:0]  state
);
    localparam [7:0] F_SYN = 8'h02, F_RST = 8'h04, F_PSH = 8'h08, F_ACK = 8'h10;

    localparam [2:0] ST_CLOSED = 3'd0, ST_SYN_SENT = 3'd1,
                     ST_EST    = 3'd2, ST_WAIT     = 3'd3;

    localparam [1:0] K_RST = 2'd0, K_SYN = 2'd1, K_DATA = 2'd2, K_ACK = 2'd3;

    // one shared timer, wide enough for the longest interval
    localparam integer T1 = (CONNECT_RETRY_CYCLES > RTO_CYCLES) ? CONNECT_RETRY_CYCLES : RTO_CYCLES;
    localparam integer TMAX = (T1 > BACKOFF_CYCLES) ? T1 : BACKOFF_CYCLES;
    localparam integer TW = $clog2(TMAX + 1);
    localparam integer CR_I = CONNECT_RETRY_CYCLES - 1;
    localparam integer RT_I = RTO_CYCLES - 1;
    localparam integer BO_I = BACKOFF_CYCLES - 1;
    localparam [TW-1:0] CR_LAST = CR_I[TW-1:0];
    localparam [TW-1:0] RT_LAST = RT_I[TW-1:0];
    localparam [TW-1:0] BO_LAST = BO_I[TW-1:0];
    localparam [3:0]    RETRY_MAX = MAX_RETRIES[3:0];

    reg [TW-1:0] timer;
    reg [3:0]    retries;
    reg [31:0]   free_ctr;            // source for the initial sequence number
    reg [31:0]   iss, snd_una, snd_max, rcv_nxt;

    reg [7:0]    pbuf [0:63];         // the line in flight (also the retransmit copy)
    reg [6:0]    fill;                // bytes received from pico_cmd so far
    reg [6:0]    pl_len;
    reg          inflight;            // a complete line is buffered, not yet ACKed
    reg          sent_once;           // ... and has been transmitted at least once

    reg          rst_pend, syn_pend, data_pend, ack_pend;
    reg          closing;             // peer sent FIN: after our ACK, reset
    reg [1:0]    tx_kind;             // what the outstanding request is

    wire rx_fin = tcp_flags[0];
    wire rx_syn = tcp_flags[1];
    wire rx_rst = tcp_flags[2];
    wire rx_ack = tcp_flags[4];
    /* verilator lint_off UNUSEDSIGNAL */
    wire [3:0] unused_flags = {tcp_flags[7:5], tcp_flags[3]};  // URG/ECE/CWR, PSH: ignored
    /* verilator lint_on UNUSEDSIGNAL */

    always @* line_ready = (state == ST_EST) && link_ok && !inflight;
    always @(posedge clk) pl_data <= pbuf[pl_addr];

    always @(posedge clk) begin
        if (line_valid && line_ready && fill < 7'd64)
            pbuf[fill[5:0]] <= line_data;
    end

    always @(posedge clk) begin
        send_ok   <= 1'b0;
        send_fail <= 1'b0;
        free_ctr  <= free_ctr + 32'd1;

        if (rst) begin
            state          <= ST_CLOSED;
            link_ok        <= 1'b0;
            timer          <= {TW{1'b0}};
            retries        <= 4'd0;
            free_ctr       <= 32'h1234_5678;
            iss <= 32'd0; snd_una <= 32'd0; snd_max <= 32'd0; rcv_nxt <= 32'd0;
            fill <= 7'd0; pl_len <= 7'd0; inflight <= 1'b0; sent_once <= 1'b0;
            rst_pend <= 1'b0; syn_pend <= 1'b0; data_pend <= 1'b0; ack_pend <= 1'b0;
            closing <= 1'b0; tx_kind <= K_ACK;
            cur_local_port <= LOCAL_PORT_BASE;
            tcp_tx_req <= 1'b0; tcp_tx_flags <= 8'd0; tcp_tx_seq <= 32'd0;
            tcp_tx_ack_num <= 32'd0; tcp_tx_len <= 7'd0;
        end else begin
            // =========================================================
            // 1. TX port: finish the outstanding request / start a new one
            // =========================================================
            if (tcp_tx_req) begin
                if (tcp_tx_ack) begin
                    tcp_tx_req <= 1'b0;
                    case (tx_kind)
                        K_RST:  rst_pend <= 1'b0;
                        K_SYN:  begin syn_pend <= 1'b0; snd_max <= iss + 32'd1; end
                        K_DATA: begin
                            data_pend <= 1'b0;
                            sent_once <= 1'b1;
                            snd_max   <= snd_una + {25'd0, pl_len};
                            timer     <= {TW{1'b0}};            // start RTO
                            if (tcp_tx_ack_num == rcv_nxt) ack_pend <= 1'b0;
                        end
                        default: begin                           // K_ACK
                            if (tcp_tx_ack_num == rcv_nxt) ack_pend <= 1'b0;
                            if (closing) begin                   // FIN handled -> reset
                                closing  <= 1'b0;
                                rst_pend <= 1'b1;
                            end
                        end
                    endcase
                end
            end else if (rst_pend) begin
                tcp_tx_req <= 1'b1; tx_kind <= K_RST;
                tcp_tx_flags <= F_RST | F_ACK; tcp_tx_seq <= snd_max;
                tcp_tx_ack_num <= rcv_nxt; tcp_tx_len <= 7'd0;
            end else if (syn_pend && state == ST_SYN_SENT) begin
                tcp_tx_req <= 1'b1; tx_kind <= K_SYN;
                tcp_tx_flags <= F_SYN; tcp_tx_seq <= iss;
                tcp_tx_ack_num <= 32'd0; tcp_tx_len <= 7'd0;
            end else if (data_pend && state == ST_EST) begin
                tcp_tx_req <= 1'b1; tx_kind <= K_DATA;
                tcp_tx_flags <= F_PSH | F_ACK; tcp_tx_seq <= snd_una;
                tcp_tx_ack_num <= rcv_nxt; tcp_tx_len <= pl_len;
            end else if (ack_pend && state == ST_EST) begin
                tcp_tx_req <= 1'b1; tx_kind <= K_ACK;
                tcp_tx_flags <= F_ACK; tcp_tx_seq <= snd_max;
                tcp_tx_ack_num <= rcv_nxt; tcp_tx_len <= 7'd0;
            end

            // =========================================================
            // 2. connection state machine
            // =========================================================
            case (state)
            ST_CLOSED: begin
                link_ok <= 1'b0;
                if (peer_mac_ok) begin
                    iss      <= free_ctr;
                    snd_una  <= free_ctr;
                    snd_max  <= free_ctr;
                    syn_pend <= 1'b1;
                    retries  <= 4'd0;
                    timer    <= {TW{1'b0}};
                    state    <= ST_SYN_SENT;
                end
            end

            ST_SYN_SENT: begin
                if (tcp_valid && rx_rst && rx_ack &&
                        tcp_ack == iss + 32'd1) begin
                    state <= ST_WAIT; timer <= {TW{1'b0}};       // refused
                end else if (tcp_valid && rx_syn && rx_ack &&
                        tcp_ack == iss + 32'd1) begin
                    rcv_nxt  <= tcp_seq + 32'd1;
                    snd_una  <= iss + 32'd1;
                    snd_max  <= iss + 32'd1;
                    syn_pend <= 1'b0;
                    ack_pend <= 1'b1;
                    link_ok  <= 1'b1;
                    retries  <= 4'd0;
                    timer    <= {TW{1'b0}};
                    state    <= ST_EST;
                end else if (timer == CR_LAST) begin
                    timer <= {TW{1'b0}};
                    if (retries == RETRY_MAX) begin
                        state <= ST_WAIT;
                    end else begin
                        retries  <= retries + 4'd1;
                        syn_pend <= 1'b1;
                    end
                end else begin
                    timer <= timer + 1'b1;
                end
            end

            ST_EST: begin
                // ---- line from pico_cmd ----
                if (line_valid && line_ready) begin
                    if (fill < 7'd64) fill <= fill + 7'd1;
                    if (line_last) begin
                        pl_len    <= (fill < 7'd64) ? fill + 7'd1 : 7'd64;
                        fill      <= 7'd0;
                        inflight  <= 1'b1;
                        sent_once <= 1'b0;
                        data_pend <= 1'b1;
                        retries   <= 4'd0;
                    end
                end

                // ---- retransmission timer ----
                if (inflight && sent_once && !data_pend) begin
                    if (timer == RT_LAST) begin
                        timer <= {TW{1'b0}};
                        if (retries == RETRY_MAX) begin
                            send_fail <= 1'b1;               // give up
                            inflight  <= 1'b0;
                            sent_once <= 1'b0;
                            rst_pend  <= 1'b1;
                            link_ok   <= 1'b0;
                            state     <= ST_WAIT;
                        end else begin
                            retries   <= retries + 4'd1;
                            data_pend <= 1'b1;               // same seq again
                        end
                    end else begin
                        timer <= timer + 1'b1;
                    end
                end

                // ---- received segment ----
                if (tcp_valid) begin
                    if (rx_rst) begin
                        if (tcp_seq == rcv_nxt) begin
                            if (inflight || fill != 7'd0) send_fail <= 1'b1;
                            inflight <= 1'b0; sent_once <= 1'b0; fill <= 7'd0;
                            data_pend <= 1'b0; ack_pend <= 1'b0;
                            link_ok <= 1'b0; timer <= {TW{1'b0}};
                            state <= ST_WAIT;
                        end
                    end else begin
                        // our line acknowledged?
                        if (rx_ack && inflight && sent_once &&
                                tcp_ack == snd_una + {25'd0, pl_len}) begin
                            send_ok   <= 1'b1;
                            snd_una   <= snd_una + {25'd0, pl_len};
                            inflight  <= 1'b0;
                            sent_once <= 1'b0;
                            data_pend <= 1'b0;
                        end
                        // retransmitted SYN+ACK (our ACK was lost): ACK again
                        if (rx_syn) ack_pend <= 1'b1;
                        // data and/or FIN from the peer
                        if (tcp_len != 16'd0 || rx_fin) begin
                            ack_pend <= 1'b1;
                            if (tcp_seq == rcv_nxt) begin
                                rcv_nxt <= rcv_nxt + {16'd0, tcp_len} +
                                           (rx_fin ? 32'd1 : 32'd0);
                                if (rx_fin) begin
                                    closing <= 1'b1;
                                    if (inflight || fill != 7'd0) send_fail <= 1'b1;
                                    inflight <= 1'b0; sent_once <= 1'b0; fill <= 7'd0;
                                    data_pend <= 1'b0;
                                    link_ok <= 1'b0;
                                end
                            end
                        end
                    end
                end

                // after the FIN's ACK went out, `closing` turned into rst_pend
                if (rst_pend && !closing && link_ok == 1'b0) begin
                    timer <= {TW{1'b0}};
                    state <= ST_WAIT;
                end
            end

            ST_WAIT: begin
                link_ok <= 1'b0;
                inflight <= 1'b0; sent_once <= 1'b0; fill <= 7'd0;
                data_pend <= 1'b0; ack_pend <= 1'b0; syn_pend <= 1'b0; closing <= 1'b0;
                if (timer == BO_LAST) begin
                    timer          <= {TW{1'b0}};
                    cur_local_port <= cur_local_port + 16'd1;
                    state          <= ST_CLOSED;
                end else begin
                    timer <= timer + 1'b1;
                end
            end

            default: state <= ST_CLOSED;
            endcase
        end
    end
endmodule
`default_nettype wire
