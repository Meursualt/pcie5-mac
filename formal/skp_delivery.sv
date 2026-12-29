// Legacy PIPE. Follow any accepted word or lock-loss separator by
// its distance from the output, including the registered result.
module proof_skp_delivery #(
    parameter int W=32,
    localparam int B=W/8, D=64/B, S=$clog2(D), T=W+B+4
) (
    input logic clk, rst_n, rx_valid, rx_data_valid, choose,
    input logic [W-1:0] rx_data,
    input logic [B-1:0] rx_k,
    input logic [2:0] rx_status,
    input logic compare_lane, reference_done, reference_valid, lane_zero,
    input logic [2:0] reference_head,
    input logic [63:0] markers,
    input logic [6:0] space, reference_space
);
    wire locked, valid, overflow;
    wire [W-1:0] raw;
    wire [B-1:0] keys;
    wire [2:0] status;
    pcie_skp_resolve #(.W(W)) dut(.*,.legacy(1'b1),.shortened(),.extended(),.train_head());

    logic started=0, previous, watching, draining, dropped, ready;
    logic [S:0] used, ahead;
    logic [T-1:0] saved;
    wire [T-1:0] incoming={rx_valid,rx_status,rx_k,rx_data};
    wire [T-1:0] outgoing={valid,status,keys,raw};
    wire arrive=rx_valid ? rx_data_valid : previous;
    wire leave=valid || (!locked && (used!=0 || previous));
    wire direct=used==0 && leave;
    wire append=arrive && !direct;
    wire [S:0] retained=used-(used!=0 && leave);
    wire pending=dut.parallel.pending;
    wire [S:0] count=dut.parallel.count;
    wire [S-1:0] slot=ahead[S-1:0]-pending;
    wire [S-1:0] last=count[S-1:0]-1'b1;
    // A simultaneous shift frees the last slot even at capacity.
    wire flush=append && retained==D && !dut.parallel.pop;

    always_ff @(posedge clk) begin
        started<=1;
        previous<=rst_n && rx_valid;
        dropped<=rst_n && flush;
        ready<=rst_n && count!=0 && (!dut.parallel.ambiguous ||
               (dut.parallel.complete && !(|dut.parallel.undecided)));
        draining<=rst_n && !previous && !rx_valid && (!reference_valid || reference_done || !compare_lane);
        if (!rst_n || flush) begin
            used<=0;
            watching<=0;
        end else begin
            used<=retained+append;
            if (append && choose) begin
                watching<=1;
                saved<=incoming;
                ahead<=retained;
            end else if (watching && leave) begin
                watching<=ahead!=0;
                ahead<=ahead-1'b1;
            end
        end
    end

    always_comb begin
        if (!started) assume(!rst_n);
        if (started && rst_n) begin
            assert(overflow==dropped);
            assert(previous==dut.parallel.previous);
            assert(count<=D && used==count+pending);
            assert(!valid || locked);
            if (used==0) assert(locked==rx_valid);
            else assert(leave==pending);
            if (direct) assert(arrive && outgoing==incoming);
            if (watching) begin
                assert(ahead<used);
                if (ahead==0 && leave) assert(outgoing==saved);
                else assert(dut.parallel.q[slot]==saved);
            end
            // With input stopped the tail is a separator. Once the
            // reference resolves, each further clock retires one item.
            if (!previous && count!=0) assert(!dut.parallel.q[last][T-1]);
            if (ready || (draining && used!=0)) assert(leave);
            cover(watching && dut.parallel.complete && dut.parallel.wait_more && rx_valid && !rx_data_valid);
            cover(count==D && rx_valid && rx_data_valid && append && dut.parallel.pop);
            cover(watching && ahead==0 && leave && !locked && rx_valid && rx_data_valid);
            cover(watching && ahead==0 && valid && draining);
            cover(!previous && !reference_valid && dut.parallel.ambiguous &&
                  dut.parallel.complete && |dut.parallel.undecided && count!=0);
        end
    end
endmodule
