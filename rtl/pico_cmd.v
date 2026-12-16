`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// pico_cmd.v  -  move request -> 8742 ASCII command line(s)      (200 MHz)
//
// One request = move axis H or V by +/-steps (1..9):
//   line for motor A, wait for the 8742's TCP ACK (send_ok), wait LINE_GAP,
//   then (only if *_B_EN) the same for motor B with the OPPOSITE sign (tilt).
// Line format:  [<addr>">"] <ch> "PR" ("+"|"-") <digit> ["\r"] "\n"
//               e.g. "1PR+1\r\n" (master)   "1>1PR-1\r\n" (slave address 1)
// Abort (any time): finish the line in flight, then send "AB\r\n" (stops ALL
// motors on all controllers). Position counters are then untrustworthy, so
// pos_valid goes low and every further request is refused until reset.
//
// SAFETY: each motor's commanded position is tracked (updated only when the
// 8742 ACKs the line). A move that would leave +/-POS_LIMIT is refused.
// =============================================================================
module pico_cmd #(
    parameter integer H_A_ADDR        = 0,          // 0 = master (no prefix), 1-31 = slave
    parameter integer H_A_CH          = 1,          // 1-4
    parameter integer H_A_INV         = 0,
    parameter integer H_B_EN          = 0,
    parameter integer H_B_ADDR        = 0,
    parameter integer H_B_CH          = 2,
    parameter integer H_B_INV         = 0,
    parameter integer V_A_ADDR        = 1,
    parameter integer V_A_CH          = 1,
    parameter integer V_A_INV         = 0,
    parameter integer V_B_EN          = 0,
    parameter integer V_B_ADDR        = 1,
    parameter integer V_B_CH          = 2,
    parameter integer V_B_INV         = 0,
    parameter integer TERM_CRLF       = 1,
    parameter integer LINE_GAP_CYCLES = 2_000_000,  // 10 ms
    parameter integer POS_LIMIT       = 5000
)(
    input  wire        clk,
    input  wire        rst,
    // move request
    input  wire        req_valid,
    input  wire [1:0]  req_axis,     // 0 = H, 1 = V
    input  wire        req_dir,      // 1 = +
    input  wire [15:0] req_steps,
    input  wire        abort_req,
    output wire        busy,
    output reg         done,
    output reg         req_rej,
    output reg         err,
    output reg         pos_valid,
    // to / from tcp_client
    input  wire        link_ok,
    output reg  [7:0]  line_data,
    output reg         line_valid,
    output reg         line_last,
    input  wire        line_ready,
    input  wire        send_ok,
    input  wire        send_fail
);
    // ---------------- constants per motor (0 H_A, 1 H_B, 2 V_A, 3 V_B) ----------
    /* verilator lint_off UNUSEDSIGNAL */
    function [7:0] dig;  input integer v; dig = 8'h30 + v[7:0]; endfunction
    /* verilator lint_on UNUSEDSIGNAL */
    function [1:0] plen; input integer a;
        plen = (a == 0) ? 2'd0 : (a < 10) ? 2'd2 : 2'd3;
    endfunction

    localparam [7:0] TERM_LEN = (TERM_CRLF != 0) ? 8'd2 : 8'd1;
    localparam integer GW = $clog2(LINE_GAP_CYCLES + 1);
    localparam integer GAP_I = LINE_GAP_CYCLES - 1;
    localparam [GW-1:0] GAP_LAST = GAP_I[GW-1:0];
    localparam signed [31:0] LIM = POS_LIMIT;

    // ---------------- state ----------------
    localparam [1:0] S_IDLE = 2'd0, S_STREAM = 2'd1, S_WAIT = 2'd2, S_GAP = 2'd3;
    reg [1:0]  state;
    reg [1:0]  cur_m;            // motor of the line being sent
    reg        cur_sign;         // 1 = '+'
    reg        abort_mode;       // current line is "AB"
    reg        second;           // motor B still to do
    reg        abort_pend;
    reg [3:0]  steps;            // latched step count (1..9)
    reg [3:0]  bi;               // byte index in the line
    reg [GW-1:0] gap;
    reg signed [31:0] pos [0:3];

    assign busy = (state != S_IDLE);

    // ---------------- current line, built on the fly ----------------
    reg [7:0] m_tens, m_ones, m_ch;
    reg [1:0] m_plen;
    always @* begin
        case (cur_m)
            2'd0: begin m_plen = plen(H_A_ADDR); m_tens = dig(H_A_ADDR/10); m_ones = dig(H_A_ADDR%10); m_ch = dig(H_A_CH); end
            2'd1: begin m_plen = plen(H_B_ADDR); m_tens = dig(H_B_ADDR/10); m_ones = dig(H_B_ADDR%10); m_ch = dig(H_B_CH); end
            2'd2: begin m_plen = plen(V_A_ADDR); m_tens = dig(V_A_ADDR/10); m_ones = dig(V_A_ADDR%10); m_ch = dig(V_A_CH); end
            default: begin m_plen = plen(V_B_ADDR); m_tens = dig(V_B_ADDR/10); m_ones = dig(V_B_ADDR%10); m_ch = dig(V_B_CH); end
        endcase
    end

    reg [7:0] cur_len;           // bytes in the current line
    reg [7:0] cur_byte;          // byte at index bi
    reg [3:0] j;                 // index after the prefix
    always @* begin
        j = 4'd0;
        if (abort_mode) begin
            cur_len = 8'd2 + TERM_LEN;
            case (bi)
                4'd0: cur_byte = "A";
                4'd1: cur_byte = "B";
                4'd2: cur_byte = (TERM_CRLF != 0) ? 8'h0D : 8'h0A;
                default: cur_byte = 8'h0A;
            endcase
        end else begin
            cur_len = {6'd0, m_plen} + 8'd5 + TERM_LEN;
            if (bi < {2'd0, m_plen}) begin
                if (m_plen == 2'd3)
                    cur_byte = (bi == 4'd0) ? m_tens : (bi == 4'd1) ? m_ones : ">";
                else
                    cur_byte = (bi == 4'd0) ? m_ones : ">";
            end else begin
                j = bi - {2'd0, m_plen};
                case (j)
                    4'd0: cur_byte = m_ch;
                    4'd1: cur_byte = "P";
                    4'd2: cur_byte = "R";
                    4'd3: cur_byte = cur_sign ? "+" : "-";
                    4'd4: cur_byte = 8'h30 + {4'd0, steps};
                    4'd5: cur_byte = (TERM_CRLF != 0) ? 8'h0D : 8'h0A;
                    default: cur_byte = 8'h0A;
                endcase
            end
        end
    end

    // ---------------- request check (soft limits) ----------------
    wire        ax_h   = (req_axis == 2'd0);
    wire        b_en   = ax_h ? (H_B_EN != 0) : (V_B_EN != 0);
    wire        sa     = req_dir ^ (ax_h ? (H_A_INV != 0) : (V_A_INV != 0));
    wire        sb     = ~req_dir ^ (ax_h ? (H_B_INV != 0) : (V_B_INV != 0));
    wire [1:0]  ma     = ax_h ? 2'd0 : 2'd2;
    wire [1:0]  mb     = ax_h ? 2'd1 : 2'd3;
    wire signed [31:0] st = {16'd0, req_steps};
    wire signed [31:0] na = pos[ma] + (sa ? st : -st);
    wire signed [31:0] nb = pos[mb] + (sb ? st : -st);
    wire        lim_ok = (na <= LIM) && (na >= -LIM) &&
                         (!b_en || ((nb <= LIM) && (nb >= -LIM)));
    wire        req_ok = (req_axis[1] == 1'b0) && (req_steps >= 16'd1) &&
                         (req_steps <= 16'd9) && link_ok && pos_valid && lim_ok;

    wire signed [31:0] cur_st = {28'd0, steps};

    always @(posedge clk) begin
        done    <= 1'b0;
        req_rej <= 1'b0;
        err     <= 1'b0;
        if (rst) begin
            state <= S_IDLE; cur_m <= 2'd0; cur_sign <= 1'b0; abort_mode <= 1'b0;
            second <= 1'b0; abort_pend <= 1'b0; steps <= 4'd1; bi <= 4'd0;
            gap <= {GW{1'b0}}; pos_valid <= 1'b1;
            pos[0] <= 32'sd0; pos[1] <= 32'sd0; pos[2] <= 32'sd0; pos[3] <= 32'sd0;
            line_data <= 8'd0; line_valid <= 1'b0; line_last <= 1'b0;
        end else begin
            if (abort_req && state != S_IDLE && !abort_mode) abort_pend <= 1'b1;

            case (state)
            S_IDLE: begin
                line_valid <= 1'b0;
                if (abort_req || abort_pend) begin
                    abort_pend <= 1'b0;
                    if (link_ok) begin
                        abort_mode <= 1'b1;
                        bi         <= 4'd0;
                        state      <= S_STREAM;
                    end else begin
                        pos_valid <= 1'b0;          // can't send; still distrust positions
                        done      <= 1'b1;
                    end
                end else if (req_valid) begin
                    if (!req_ok) begin
                        req_rej <= 1'b1;
                    end else begin
                        abort_mode <= 1'b0;
                        steps      <= req_steps[3:0];
                        cur_m      <= ma;
                        cur_sign   <= sa;
                        second     <= b_en;
                        bi         <= 4'd0;
                        state      <= S_STREAM;
                    end
                end
            end

            S_STREAM: begin
                if (send_fail || !link_ok) begin
                    line_valid <= 1'b0;
                    err  <= 1'b1;
                    done <= 1'b1;
                    state <= S_IDLE;
                end else if (line_valid && line_ready) begin   // byte accepted
                    if (line_last) begin
                        line_valid <= 1'b0;
                        state      <= S_WAIT;
                    end else begin
                        line_data  <= cur_byte;                // bi already advanced
                        line_last  <= ({4'd0, bi} == cur_len - 8'd1);
                        bi         <= bi + 4'd1;
                    end
                end else if (!line_valid) begin                // first byte
                    line_data  <= cur_byte;
                    line_last  <= ({4'd0, bi} == cur_len - 8'd1);
                    line_valid <= 1'b1;
                    bi         <= bi + 4'd1;
                end
            end

            S_WAIT: begin
                if (send_fail) begin
                    err  <= 1'b1;
                    done <= 1'b1;
                    state <= S_IDLE;
                end else if (send_ok) begin
                    if (abort_mode) begin
                        pos_valid  <= 1'b0;
                        abort_mode <= 1'b0;
                        done       <= 1'b1;
                        state      <= S_IDLE;
                    end else begin
                        pos[cur_m] <= pos[cur_m] + (cur_sign ? cur_st : -cur_st);
                        if (abort_pend) begin              // skip the rest, abort now
                            done  <= 1'b1;
                            state <= S_IDLE;
                        end else begin
                            gap   <= {GW{1'b0}};
                            state <= S_GAP;
                        end
                    end
                end
            end

            S_GAP: begin
                if (abort_pend) begin
                    done  <= 1'b1;
                    state <= S_IDLE;
                end else if (gap == GAP_LAST) begin
                    if (second) begin
                        second   <= 1'b0;
                        cur_m    <= cur_m + 2'd1;          // A -> B of the same axis
                        cur_sign <= ~cur_sign ^ ((cur_m == 2'd0) ? ((H_A_INV != 0) ^ (H_B_INV != 0))
                                                                 : ((V_A_INV != 0) ^ (V_B_INV != 0)));
                        bi       <= 4'd0;
                        state    <= S_STREAM;
                    end else begin
                        done  <= 1'b1;
                        state <= S_IDLE;
                    end
                end else begin
                    gap <= gap + 1'b1;
                end
            end
            endcase
        end
    end
endmodule
`default_nettype wire
