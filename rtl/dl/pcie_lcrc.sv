// Parallel CRC-32 of sequence bytes followed by the useful TLP dwords.
// The masks are elaboration constants. Each result bit is an XOR reduction,
// so the combinational depth does not grow by one stage per payload bit.
module pcie_lcrc #(
    parameter int TLP_W=1184
) (
    input  logic [TLP_W-1:0] packet,
    input  logic [10:0] dwords,
    input  logic [11:0] seq,
    output logic [31:0] lcrc
);
    // Prepend the two sequence bytes and invert the first 32 input bits
    // to inject the all-ones seed before alignment. Leading pad stays 0.
    wire [TLP_W+15:0] seeded={packet[TLP_W-1:16],~packet[15:0],
                              ~seq[7:0],4'hf,~seq[11:8]};
    wire [TLP_W+15:0] aligned=seeded<<(TLP_W-32*dwords);
    wire [31:0] result;
    pcie_crc #(.BITS(TLP_W+16)) update_crc(.data(aligned),.value(result));
    assign lcrc=~result;
endmodule
