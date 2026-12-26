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
    import pcie_dl_pkg::*;
    wire [TLP_W-1:0] seeded={packet[TLP_W-1:32],packet[31:0]^seq_crc(seq)};
    wire [TLP_W-1:0] aligned=seeded<<(TLP_W-32*dwords);
    wire [31:0] result;
    pcie_crc #(.BITS(TLP_W)) update_crc(.data(aligned),.value(result));
    assign lcrc=~result;
endmodule
