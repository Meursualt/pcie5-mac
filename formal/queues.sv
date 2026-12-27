// Base 5.0 sections 2.4 through 2.6. Compare the four-way x16 input
// against scalar, in-order insertion after retiring the three heads.
module proof_queues (
    input logic clk, rst_n, link_up,
    input logic [3:0] accept,
    input logic [132:0] posted_cfg,
    input logic [4735:0] packets,
    input logic [43:0] sizes,
    input logic [2:0] ready,
    input logic [1:0] watch_queue, watch_slot
);
    import pcie_dl_pkg::*;
    localparam int T=1184;
    wire [2:0] valid;
    wire [132:0] rx_posted_cfg;
    wire [3*T-1:0] data;
    wire [32:0] dwords;
    wire [26:0] returned;
    wire overflow, malformed_tlp;
    pcie_rx_queues #(.TLP_W(T),.NT(4),.DEPTH(4),.CPL_DEPTH(4),.POST_CFG_W(133)) dut(.*);

    logic started=0, excess, reject;
    logic [2:0] used[3], fill[3], debt[3][4], wait_for[3][4];
    logic [1:0] head[3], owner, watched;
    logic [T+10:0] saved, replacement;
    logic [132:0] policy, next_policy;
    wire [2:0] pop;
    // debt counts earlier writes in FIFO order, independent of RAM addresses.
    for (genvar c=0;c<3;c++) begin : model
        wire available=link_up && used[c]!=0 && (c==POSTED || debt[c][0]==0);
        assign pop[c]=available && ready[c];
        wire [1:0] distance=watched-head[c];
        always_comb if (started) begin
            assert(used[c]<=4);
            assert(dut.queue[c].count==used[c]);
            assert(dut.queue[c].read_ptr==head[c]);
            assert(dut.queue[c].write_ptr==head[c]+used[c][1:0]);
            assert(valid[c]==available);
            if (owner==c && {1'b0,distance}<used[c]) begin
                assert(dut.queue[c].mem[watched][T+10:0]==saved);
                if (distance==0 && available) begin
                    assert({dwords[11*c+:11],data[T*c+:T]}==saved);
                    if (c==POSTED) assert(rx_posted_cfg==policy);
                    assert(returned[9*c+:9]==data_credits(saved[31:0]));
                end
            end
        end
        if (c==POSTED) always_comb if (started && owner==c && {1'b0,distance}<used[c])
            assert(dut.queue[c].mem[watched][T+11+:133]==policy);
        if (c!=POSTED) for (genvar j=0;j<4;j++) begin : position
            wire [1:0] slot=head[c]+2'(j);
            always_comb if (started && j<used[c]) begin
                assert(debt[c][j]<=used[POSTED]);
                assert(dut.queue[c].prior[slot]==debt[c][j]);
            end
        end
    end

    always_comb begin
        logic [1:0] cls, tail;
        logic [2:0] ahead;
        excess=0; reject=0; replacement=saved; next_policy=policy; tail=0;
        for (int c=0;c<3;c++) begin
            fill[c]=used[c]-pop[c];
            for (int j=0;j<4;j++) begin
                ahead=debt[c][(j+pop[c])%4];
                wait_for[c][j]=ahead==0 ? 0 : ahead-pop[POSTED];
            end
        end
        for (int i=0;i<4;i++) begin
            cls=credit_class(packets[T*i+:8]);
            if (accept[i]) begin
                if (cls==INVALID || sizes[11*i+:11]>T/32) reject=1;
                else if (fill[cls]==4) excess=1;
                else begin
                    tail=head[cls]+pop[cls]+fill[cls][1:0];
                    if (cls==owner && tail==watched) begin
                        replacement={sizes[11*i+:11],packets[T*i+:T]};
                        next_policy=posted_cfg;
                    end
                    if (cls!=POSTED) wait_for[cls][fill[cls][1:0]]=fill[POSTED];
                    fill[cls]=fill[cls]+1'b1;
                end
            end
        end
    end

    // One arbitrary queue and location represent all twelve storage slots.
    always_ff @(posedge clk) begin
        started<=1;
        if (!rst_n || !link_up) begin
            owner<=watch_queue; watched<=watch_slot;
            for (int c=0;c<3;c++) begin used[c]<=0; head[c]<=0; end
        end else begin
            saved<=replacement; policy<=next_policy;
            for (int c=0;c<3;c++) begin
                used[c]<=fill[c]; head[c]<=head[c]+pop[c];
                for (int j=0;j<4;j++) debt[c][j]<=wait_for[c][j];
            end
        end
    end
    always_comb if (!started) assume(!rst_n);
    always_comb if (started) begin
        assert(overflow==(link_up && excess));
        assert(malformed_tlp==reject);
    end
endmodule
