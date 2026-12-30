// For an arbitrary parser state, including a carry into byte zero,
// all TLPs after the first end fit completely within the current beat.
module proof_multi_tlp #(
    parameter int LANES=16, PIPE_WIDTH=32, MAX_PAYLOAD=128,
    localparam int B=LANES*PIPE_WIDTH/8, P=$clog2(B+1), NT=(B+19)/20
) (
    input logic clk, legacy, block_start,
    input logic [4:0] link_width,
    input logic [8*B-1:0] data,
    input logic [B-1:0] data_k,
    input logic [$clog2(B)-1:0] index
);
    pcie_rx_framer #(.LANES(LANES),.PIPE_WIDTH(PIPE_WIDTH),.MAX_PAYLOAD(MAX_PAYLOAD)) dut(
        .clk,.rst_n(1'b1),.clear(1'b0),.valid(1'b1),.os_boundary(1'b0),
        .legacy,.link_width,.block_start,.data,.data_k);
    for (genvar i=1;i<NT;i++) begin : check_end
        wire [P-1:0] stop=dut.ends[P*i+:P];
        wire [10:0] count=dut.sizes[11*i+:11];
        // Index the original data bus directly. A byte after the
        // advertised DWs must be zero, even next to another TLP.
        wire [7:0] expected=index<4*count ? data[8*(stop-4-4*count+index)+:8] : 0;
        always_comb if (dut.done[i]) begin
            assert(stop<=B && 4+4*count<=stop);
            assert(count>=3);
            assert(dut.extract[i].packet[8*index+:8]==expected);
        end
    end
endmodule
