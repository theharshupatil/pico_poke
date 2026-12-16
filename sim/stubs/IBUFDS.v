`timescale 1ns/1ps
// Simulation-only stand-in for the Xilinx IBUFDS primitive. NEVER add to Vivado.
module IBUFDS (output wire O, input wire I, input wire IB);
    assign O = I;
    /* verilator lint_off UNUSEDSIGNAL */
    wire unused = IB;
    /* verilator lint_on UNUSEDSIGNAL */
endmodule
