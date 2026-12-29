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
    input logic [3:0] reference_head,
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

    // Locate the candidate independently by counting data before each
    // COM. Add the lead on the opposite side to avoid signed distances.
    wire [B-1:0] same_column, needs_column;
    wire [16/B-1:0] intact;
    for (genvar i=0;i<16/B;i++) assign intact[i]=dut.parallel.q[i][T-1];
    wire [B-1:0] candidates=dut.parallel.candidate;
    for (genvar j=0;j<B;j++) begin : column
        logic [7:0] position;
        always_comb begin
            position=8'(reference_space);
            for (int n=0;n<j;n++)
                if (!dut.parallel.q[0][W+n] ||
                    (dut.parallel.q[0][8*n+:8]!=pcie_pkg::COM && dut.parallel.q[0][8*n+:8]!=pcie_pkg::SKP))
                    position=position+1;
        end
        wire possible_sdp=dut.parallel.flags[j+1] && dut.parallel.window[8*(j+1)+:8]==pcie_pkg::SDP;
        assign needs_column[j]=candidates[j] && lane_zero==possible_sdp && position>=8'(space);
        assign same_column[j]=reference_head[3] && 8'(space)+reference_head[2:0]==position;
    end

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
            if (count==16/B && arrive) begin
                assert(dut.parallel.complete);
                assert(dut.parallel.window[128+:W]==rx_data);
                assert(dut.parallel.flags[16+:B]==rx_k);
                assert(dut.parallel.lost[16/B]==!rx_valid);
                if (!rx_valid) assert(!(|candidates[B-1:1]));
            end else if (count==16/B && &intact && dut.parallel.ambiguous) begin
                assert(!dut.parallel.pop);
            end
            if (dut.parallel.ambiguous && dut.parallel.complete) begin
                if (!(|(candidates & ~same_column))) assert(dut.parallel.pop);
                // Deskew reports at most 64 free entries plus one beat.
                if (reference_space<=64+B && compare_lane && !reference_done &&
                    (previous || reference_valid)) begin
                    if (|(needs_column & ~same_column)) assert(!dut.parallel.pop);
                    cover(dut.parallel.arriving && reference_head[2:0]!=0 &&
                          |(needs_column & same_column) && dut.parallel.pop);
                    cover(pending && reference_head[3] && |(needs_column & ~same_column));
                end
            end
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
