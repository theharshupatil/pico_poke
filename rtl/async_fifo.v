`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// async_fifo.v  -  dual-clock FIFO (Gray-code pointers, 2-FF synchronizers)
//
// READ STYLE: first-word-fall-through (FWFT).
//   `rdata` always shows the oldest word while `empty` is 0.
//   Pulse `rd_en` for one rclk cycle to drop that word.  `rdata`/`empty`
//   are valid again one rclk cycle after the pop.
//
// Classic design: binary + Gray pointers of ADDR_W+1 bits.  Only the Gray
// pointers cross clock domains, through two flops each.  Gray code changes
// one bit per increment, so a pointer caught mid-change is off by at most one
// position, which only makes full/empty pessimistic (safe), never wrong.
//
// wrst resets the write side, rrst the read side.  Assert both together
// (each synchronous to its own clock) after power-up.
// =============================================================================
module async_fifo #(
    parameter integer WIDTH  = 10,
    parameter integer ADDR_W = 8                 // depth = 2^ADDR_W
)(
    input  wire              wclk,
    input  wire              wrst,
    input  wire              wr_en,
    input  wire [WIDTH-1:0]  wdata,
    output reg               full,
    input  wire              rclk,
    input  wire              rrst,
    input  wire              rd_en,
    output wire [WIDTH-1:0]  rdata,
    output reg               empty
);
    localparam integer DEPTH = 1 << ADDR_W;

    reg [WIDTH-1:0] mem [0:DEPTH-1];

    // ---------------- write side ----------------
    reg  [ADDR_W:0] wbin, wgray;
    reg  [ADDR_W:0] rbin, rgray;      // read side, declared early (used by the write side)
    (* ASYNC_REG = "TRUE" *) reg [ADDR_W:0] wq1_rgray, wq2_rgray;
    wire [ADDR_W:0] wbin_next  = wbin + {{ADDR_W{1'b0}}, (wr_en & ~full)};
    wire [ADDR_W:0] wgray_next = (wbin_next >> 1) ^ wbin_next;

    always @(posedge wclk) begin
        if (wr_en && !full)
            mem[wbin[ADDR_W-1:0]] <= wdata;
    end

    always @(posedge wclk) begin
        if (wrst) begin
            wbin      <= {(ADDR_W+1){1'b0}};
            wgray     <= {(ADDR_W+1){1'b0}};
            wq1_rgray <= {(ADDR_W+1){1'b0}};
            wq2_rgray <= {(ADDR_W+1){1'b0}};
            full      <= 1'b0;
        end else begin
            wbin      <= wbin_next;
            wgray     <= wgray_next;
            wq1_rgray <= rgray;
            wq2_rgray <= wq1_rgray;
            // full: write pointer is one lap ahead of the read pointer
            full <= (wgray_next == {~wq2_rgray[ADDR_W:ADDR_W-1], wq2_rgray[ADDR_W-2:0]});
        end
    end

    // ---------------- read side ----------------
    // (rbin/rgray are declared above: the write side already reads rgray)
    (* ASYNC_REG = "TRUE" *) reg [ADDR_W:0] rq1_wgray, rq2_wgray;
    wire [ADDR_W:0] rbin_next  = rbin + {{ADDR_W{1'b0}}, (rd_en & ~empty)};
    wire [ADDR_W:0] rgray_next = (rbin_next >> 1) ^ rbin_next;

    assign rdata = mem[rbin[ADDR_W-1:0]];

    always @(posedge rclk) begin
        if (rrst) begin
            rbin      <= {(ADDR_W+1){1'b0}};
            rgray     <= {(ADDR_W+1){1'b0}};
            rq1_wgray <= {(ADDR_W+1){1'b0}};
            rq2_wgray <= {(ADDR_W+1){1'b0}};
            empty     <= 1'b1;
        end else begin
            rbin      <= rbin_next;
            rgray     <= rgray_next;
            rq1_wgray <= wgray;
            rq2_wgray <= rq1_wgray;
            empty     <= (rgray_next == rq2_wgray);
        end
    end
endmodule
`default_nettype wire
