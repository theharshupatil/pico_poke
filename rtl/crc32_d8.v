`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// crc32_d8.v  -  Ethernet CRC-32, one byte per step (pure combinational)
//
// Reflected algorithm, polynomial 0xEDB88320, LSB of each byte first.
//   - Start the running register at 32'hFFFF_FFFF.
//   - TX: FCS to send = ~crc after the last data byte, sent LSB byte first.
//   - RX: run over data + the 4 received FCS bytes; a good frame leaves the
//         (un-inverted) register at the magic residue 32'hDEBB_20E3.
// Check value: CRC-32("123456789") = ~crc = 32'hCBF4_3926.
// =============================================================================
module crc32_d8 (
    input  wire [31:0] crc_in,   // running CRC register
    input  wire [7:0]  data,     // next byte
    output reg  [31:0] crc_out   // register after absorbing `data`
);
    integer i;
    reg [31:0] c;

    always @* begin
        c = crc_in;
        for (i = 0; i < 8; i = i + 1) begin
            if (c[0] ^ data[i]) c = (c >> 1) ^ 32'hEDB8_8320;
            else                c = (c >> 1);
        end
        crc_out = c;
    end
endmodule
`default_nettype wire
