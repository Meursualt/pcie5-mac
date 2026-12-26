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
    function automatic logic [TLP_W-1:0] taps(input int bit_no);
        logic [31:0] impulse, word;
        impulse=32'hedb88320;
        for (int i=TLP_W/32-1;i>=0;i--) begin
            for (int j=31;j>=0;j--) begin
                word[j]=impulse[bit_no];
                impulse=(impulse>>1) ^ (impulse[0] ? 32'hedb88320 : 0);
            end
            taps[32*i+:32]=word;
        end
    endfunction
    wire [TLP_W-1:0] seeded={packet[TLP_W-1:32],packet[31:0]^seq_crc(seq)};
    wire [TLP_W-1:0] aligned=seeded<<(TLP_W-32*dwords);
    for (genvar i=0;i<32;i++) begin : result
        localparam logic [TLP_W-1:0] MASK=taps(i);
        assign lcrc[i]=~^(aligned & MASK);
    end
endmodule
