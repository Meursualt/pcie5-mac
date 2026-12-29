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
    output logic [LANES-1:0] mixed_data, available,
    output logic [LANES*($clog2(DEPTH)+1)-1:0] relative_space,
    output logic [PIPE_WIDTH/8-1:0] idle_symbols,
    output logic [LANES*PIPE_WIDTH-1:0] data_out,
    output logic [LANES*PIPE_WIDTH/8-1:0] k_out
);
    localparam int B=PIPE_WIDTH/8;
    localparam int A=$clog2(DEPTH);
    wire [LANES-1:0] head, marker, no_room;
    wire [LANES*PIPE_WIDTH-1:0] lanes;
    wire [LANES*B-1:0] codes;
    wire ready = |active && &(available | ~active);
    wire pop = !clear && ready;
    wire mismatch = (|(head & active) && |(~head & active)) ||
                    (|(marker & active) && |(~marker & active));
    // Every pop frees a whole beat, enough for any arriving mask.
    // Compare against registered space only when the head cannot retire.
    assign error = !clear && (ready ? mismatch : |no_room);
    // Report physical Data Block lanes only when another lane has a marker.
    assign mixed_data=pop && |(marker & active) ? active & head & ~marker : '0;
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
        // Compare lanes before the common retirement of this beat.
        assign relative_space[(A+1)*lane+:(A+1)]=space;
        // Account for retiring words before the arriving symbols are counted.
        wire [A:0] room=space+(pop ? (A+1)'(B) : 0);
        assign no_room[lane]=active[lane] && n>space;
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
