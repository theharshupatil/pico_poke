`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// dbg_fmt.v  -  print network/motor events on the debug UART  (optional)
//
// One line per event, each ending in \r\n:
//   "ARP OK"   peer MAC learned            "S=n"   TCP state changed to n
//   "OK"       a line was ACKed            "FAIL"  a line was given up
//   "AB"       abort requested
//   TCP states: 0 CLOSED, 1 SYN_SENT, 2 ESTABLISHED, 3 WAIT_RETRY
// Events are latched as flags and printed one at a time; a flag already set
// is not counted twice (fine for a debug tool).
// =============================================================================
module dbg_fmt (
    input  wire       clk,
    input  wire       rst,
    input  wire       peer_mac_ok,
    input  wire [2:0] tcp_state,
    input  wire       send_ok,
    input  wire       send_fail,
    input  wire       abort_req,
    output reg  [7:0] tx_data,
    output reg        tx_start,
    input  wire       tx_busy
);
    localparam [2:0] M_ARP = 3'd0, M_ST = 3'd1, M_OK = 3'd2, M_FAIL = 3'd3, M_AB = 3'd4;

    reg       f_arp, f_st, f_ok, f_fail, f_ab;
    reg       mac_q;
    reg [2:0] st_q, st_print;
    reg [2:0] msg;
    reg [3:0] ci;              // char index
    reg       sending, waiting_hi;

    // ---- message text ----
    reg [7:0] ch;
    reg [3:0] len;
    always @* begin
        ch = 8'h0A; len = 4'd2;
        case (msg)
            M_ARP: begin
                len = 4'd8;
                case (ci) 4'd0: ch = "A"; 4'd1: ch = "R"; 4'd2: ch = "P"; 4'd3: ch = " ";
                          4'd4: ch = "O"; 4'd5: ch = "K"; 4'd6: ch = 8'h0D; default: ch = 8'h0A; endcase
            end
            M_ST: begin
                len = 4'd5;
                case (ci) 4'd0: ch = "S"; 4'd1: ch = "="; 4'd2: ch = 8'h30 + {5'd0, st_print};
                          4'd3: ch = 8'h0D; default: ch = 8'h0A; endcase
            end
            M_OK: begin
                len = 4'd4;
                case (ci) 4'd0: ch = "O"; 4'd1: ch = "K"; 4'd2: ch = 8'h0D; default: ch = 8'h0A; endcase
            end
            M_FAIL: begin
                len = 4'd6;
                case (ci) 4'd0: ch = "F"; 4'd1: ch = "A"; 4'd2: ch = "I"; 4'd3: ch = "L";
                          4'd4: ch = 8'h0D; default: ch = 8'h0A; endcase
            end
            default: begin                                   // M_AB
                len = 4'd4;
                case (ci) 4'd0: ch = "A"; 4'd1: ch = "B"; 4'd2: ch = 8'h0D; default: ch = 8'h0A; endcase
            end
        endcase
    end

    always @(posedge clk) begin
        tx_start <= 1'b0;
        if (rst) begin
            f_arp <= 1'b0; f_st <= 1'b0; f_ok <= 1'b0; f_fail <= 1'b0; f_ab <= 1'b0;
            mac_q <= 1'b0; st_q <= 3'd0; st_print <= 3'd0; msg <= M_OK; ci <= 4'd0;
            sending <= 1'b0; waiting_hi <= 1'b0; tx_data <= 8'd0;
        end else begin
            // ---- latch events ----
            mac_q <= peer_mac_ok;
            st_q  <= tcp_state;
            if (peer_mac_ok && !mac_q) f_arp <= 1'b1;
            if (tcp_state != st_q)     f_st  <= 1'b1;
            if (send_ok)               f_ok  <= 1'b1;
            if (send_fail)             f_fail <= 1'b1;
            if (abort_req)             f_ab  <= 1'b1;

            if (!sending) begin
                ci <= 4'd0;
                if      (f_fail) begin msg <= M_FAIL; f_fail <= 1'b0; sending <= 1'b1; end
                else if (f_ab)   begin msg <= M_AB;   f_ab   <= 1'b0; sending <= 1'b1; end
                else if (f_ok)   begin msg <= M_OK;   f_ok   <= 1'b0; sending <= 1'b1; end
                else if (f_st)   begin msg <= M_ST;   f_st   <= 1'b0; sending <= 1'b1;
                                       st_print <= tcp_state; end
                else if (f_arp)  begin msg <= M_ARP;  f_arp  <= 1'b0; sending <= 1'b1; end
            end else if (!waiting_hi && !tx_busy && !tx_start) begin
                tx_data    <= ch;                 // send char ci
                tx_start   <= 1'b1;
                waiting_hi <= 1'b1;
            end else if (waiting_hi && tx_busy) begin
                waiting_hi <= 1'b0;               // uart took it; wait for it to finish
                if (ci == len - 4'd1) sending <= 1'b0;
                ci <= ci + 4'd1;
            end
        end
    end
endmodule
`default_nettype wire
