// Linear CRC update starting at zero, bit 0 first. Each result bit is
// an XOR reduction. Both polynomials use the reflected bit order.
module pcie_crc #(
    parameter int BITS=32, WIDTH=32,
    localparam logic [WIDTH-1:0] POLY=WIDTH==16 ? WIDTH'(16'hd008) : WIDTH'(32'hedb88320)
) (
    input  logic [BITS-1:0] data,
    output logic [WIDTH-1:0] value
);
    function automatic logic [BITS-1:0] taps(input int bit_no);
        logic [WIDTH-1:0] impulse;
        logic [7:0] mask;
        impulse=POLY;
        for (int i=BITS/8-1;i>=0;i--) begin
            for (int j=7;j>=0;j--) begin
                mask[j]=impulse[bit_no];
                impulse=(impulse>>1) ^ (impulse[0] ? POLY : 0);
            end
            taps[8*i+:8]=mask;
        end
    endfunction
    for (genvar i=0;i<WIDTH;i++) begin : result
        localparam logic [BITS-1:0] MASK=taps(i);
        assign value[i]=^(data & MASK);
    end
endmodule
