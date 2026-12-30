// Per-lane occupancy, FIFO order and alignment at the PIPE receive boundary.
// Watch an arbitrary physical slot in every lane without copying the RAM.
module proof_deskew #(
    parameter int W=32, N=2, DEPTH=64,
    localparam int B=W/8, A=$clog2(DEPTH)
) (
    input logic clk, rst_n, clear, reversed,
    input logic [4:0] link_width,
    input logic [3:0] lane_base,
    input logic [N-1:0] start_block, ordered,
    input logic [N*W-1:0] data_in,
    input logic [N*B-1:0] data_k, keep,
    input logic [A-1:0] watch_slot
);
    wire [N-1:0] active=((N'(1)<<link_width)-1'b1)<<lane_base;
    wire valid, block_start, os_boundary, error;
    wire [B-1:0] idle_symbols;
    wire [N*W-1:0] data_out;
    wire [N*B-1:0] k_out;
    pcie_deskew #(.LANES(N),.PIPE_WIDTH(W),.DEPTH(DEPTH)) dut(.*,.mixed_data(),.available(),.relative_space());

    logic started=0;
    logic [A-1:0] watched;
    always_ff @(posedge clk) begin
        started<=1;
        if (!rst_n) watched<=watch_slot;
    end
    wire [N-1:0] ready, over, flag, marker;
    wire retire=!clear && |active && &(ready | ~active);
    wire conflict=|(active & (flag ^ {N{flag[lane_base]}})) ||
                  |(active & (marker ^ {N{marker[lane_base]}}));
    wire fail=|over || (retire && conflict);
    wire aligned=retire && !conflict;
    always_comb begin
        if (!started) assume(!rst_n);
        assume(link_width+5'(lane_base)<=N);
        assume((link_width & (link_width-1'b1))==0);
        if (started && rst_n) begin
            assert(error==fail);
            assert(!(retire && |over));
            assert(valid==(aligned && !marker[lane_base]));
            assert(os_boundary==(aligned && marker[lane_base]));
            if (aligned) assert(block_start==flag[lane_base]);
            cover(retire && conflict);
            cover(valid && reversed && link_width>1);
            cover(os_boundary);
            cover(|over);
        end
    end

    // Check idle Symbol Times after lane selection and reversal.
    for (genvar t=0;t<B;t++) begin : column
        wire [N-1:0] busy;
        for (genvar j=0;j<N;j++) begin
            wire [6:0] offset=t*link_width+j;
            assign busy[j]=j<link_width && (k_out[offset] || |data_out[8*offset+:8]);
        end
        always_comb if (started && rst_n && valid) assert(idle_symbols[t]==!(|busy));
    end

    for (genvar i=0;i<N;i++) begin : model
        logic [A:0] count;
        logic [A-1:0] head;
        wire [A-1:0] distance=watched-head;
        wire [A:0] retained=count-(retire ? (A+1)'(B) : 0);
        wire [10:0] front=dut.fifo[i].bank[0].mem[head/B];
        wire [10:0] slot [0:B-1];
        for (genvar b=0;b<B;b++)
            assign slot[b]=dut.fifo[i].bank[b].mem[watched/B];
        assign flag[i]=front[9];
        assign marker[i]=front[10];
        assign ready[i]=count>=B;
        logic [A-1:0] dest;
        logic [A:0] arriving;
        logic [10:0] saved, replacement;
        always_comb begin
            dest=head+count[A-1:0];
            arriving=0;
            replacement=saved;
            for (int j=0;j<B;j++) if (keep[B*i+j]) begin
                if (dest==watched)
                    replacement={j==0 && ordered[i],j==0 && start_block[i],
                                 data_k[B*i+j],data_in[W*i+8*j+:8]};
                dest=dest+1'b1;
                arriving=arriving+1'b1;
            end
        end
        assign over[i]=active[i] && !clear && arriving+retained>DEPTH;
        always_ff @(posedge clk) begin
            if (!rst_n || clear || !active[i] || fail) begin
                count<=0;
                head<=0;
            end else begin
                saved<=replacement;
                count<=retained+arriving;
                if (retire) head<=head+A'(B);
            end
        end
        // Calculate the output byte index from its physical origin.
        wire [4:0] lane=reversed ? link_width-1'b1-(5'(i)-lane_base) : 5'(i)-lane_base;
        wire [6:0] pos=distance*link_width+lane;
        always_comb if (started && rst_n) begin
            assert(count<=DEPTH);
            assert(dut.fifo[i].space==DEPTH-count);
            assert(head%B==0);
            assert(dut.fifo[i].rp==head);
            assert(dut.fifo[i].wp==head+count[A-1:0]);
            if (distance<count) begin
                assert(slot[watched%B]==saved);
                if (aligned && active[i] && distance<B)
                    assert({k_out[pos],data_out[8*pos+:8]}==saved[8:0]);
            end
            if (i==0) begin
                if (B>1) cover(valid && active[i] && head+count[A-1:0]==A'(DEPTH-1) && arriving>=2);
                cover(valid && active[i] && count==DEPTH && arriving==B);
                cover(valid && active[i] && head==DEPTH-B && arriving!=0);
            end
        end
    end
endmodule
