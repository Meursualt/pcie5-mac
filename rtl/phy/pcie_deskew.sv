// All active lanes retire the same number of symbols. Per-lane buffering
// absorbs lane skew, PIPE gaps, and variable-length clock compensation sets.
module pcie_deskew #(
    parameter int LANES=4,
    parameter int PIPE_WIDTH=32,
    parameter int DEPTH=64
) (
    input  logic clk, rst_n, clear,
    input  logic [LANES-1:0] active, start_block, ordered,
    input  logic [4:0] link_width,
    input  logic [3:0] lane_base,
    input  logic reversed,
    input  logic [LANES*PIPE_WIDTH-1:0] data_in,
    input  logic [LANES*PIPE_WIDTH/8-1:0] data_k, keep,
    output logic valid, block_start, os_boundary, error,
    output logic [LANES-1:0] mixed_data,
    output logic [PIPE_WIDTH/8-1:0] idle_symbols,
    output logic [LANES*PIPE_WIDTH-1:0] data_out,
    output logic [LANES*PIPE_WIDTH/8-1:0] k_out
);
    localparam int B=PIPE_WIDTH/8;
    localparam int A=$clog2(DEPTH);
    wire [LANES-1:0] available, head, marker, overflow;
    wire [LANES*PIPE_WIDTH-1:0] lanes;
    wire [LANES*B-1:0] codes;
    wire pop = !clear && |active && &(available | ~active);
    wire mismatch = (|(head & active) && |(~head & active)) ||
                    (|(marker & active) && |(~marker & active));
    assign error = |overflow || (pop && mismatch);
    // Report physical Data Block lanes only when another lane has a marker.
    assign mixed_data=pop && |(marker & active) ? active & head & ~marker : '0;
    // A pop frees B slots in every active lane. A beat can write at
    // most B, so overflow and pop are mutually exclusive. The current
    // head can retire independently of incoming symbol counts.
    wire aligned = pop && !mismatch;
    assign os_boundary = aligned && |(marker & active);
    assign valid = aligned && !(|(marker & active));
    // Like data_out, block_start is consumed only with valid. Read it
    // directly from the queued head, independently of arriving symbols.
    assign block_start = |(head & available & active);

    for (genvar lane=0;lane<LANES;lane++) begin : fifo
        logic [10:0] mem [0:DEPTH-1];
        logic [A-1:0] wp, rp;
        logic [A:0] space;
        wire [B-1:0] mask=keep[B*lane+:B];
        wire [A:0] n= $countones(mask);
        // Account for retiring words before the arriving symbols are counted.
        wire [A:0] room=space+(pop ? (A+1)'(B) : 0);
        assign overflow[lane]=!clear && active[lane] && n>room;
        assign available[lane]=space<=(A+1)'(DEPTH-B);
        assign head[lane]=mem[rp][9];
        assign marker[lane]=mem[rp][10];
        for (genvar i=0;i<B;i++) begin : queue
            wire [A-1:0] index=rp+A'(i);
            wire [A-1:0] dest=wp+A'($countones(mask & B'((1<<i)-1)));
            localparam int J=lane*B+i;
            assign lanes[8*J+:8]=mem[index][7:0];
            assign codes[J]=mem[index][8];
            always_ff @(posedge clk)
                if (active[lane] && mask[i])
                    mem[dest]<={i==0 && ordered[lane],i==0 && start_block[lane],
                                data_k[J],data_in[8*J+:8]};
        end
        always_ff @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin wp<=0; rp<=0; space<=(A+1)'(DEPTH); end
            else if (!active[lane] || clear || error) begin wp<=0; rp<=0; space<=(A+1)'(DEPTH); end
            else begin
                wp<=wp+n[A-1:0];
                if (pop) rp<=rp+A'(B);
                space<=room-n;
            end
        end
    end

    // Each column is a single Symbol Time after lane alignment.
    for (genvar j=0;j<B;j++) begin : symbol_time
        wire [LANES-1:0] idle;
        for (genvar i=0;i<LANES;i++)
            assign idle[i]=!codes[B*i+j] && lanes[PIPE_WIDTH*i+8*j+:8]==0;
        assign idle_symbols[j]=&(idle | ~active);
    end
    pcie_lane_map #(.LANES(LANES),.PIPE_WIDTH(PIPE_WIDTH),.RX(1)) unstripe(
        .link_width,.lane_base,.reversed,.data_in(lanes),.k_in(codes),.data_out,.k_out);
endmodule
