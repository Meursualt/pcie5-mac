// Base 5.0 sections 2.4 to 2.6 and 2.9. Compare the four-way x16 input
// against scalar, in-order insertion after retiring the three heads.
module proof_queues #(parameter bit ROOT_PORT=0, localparam int T=256*8+160) (
    input logic clk, rst_n, link_up,
    input logic [3:0] accept, np_route,
    input logic [132:0] posted_cfg,
    input logic [4*T-1:0] packets,
    input logic [43:0] sizes,
    input logic [2:0] ready,
    input logic [1:0] watch_queue,
    input logic [2:0] watch_slot
);
    import pcie_dl_pkg::*;
    wire [2:0] valid;
    wire [2:0] rx_cpl_level, rx_cpl_prior;
    wire [132:0] rx_posted_cfg;
    wire [2:1] rx_oversize;
    wire [3*T-1:0] data;
    wire [32:0] dwords;
    wire [26:0] returned;
    wire overflow, malformed_tlp, rx_np_upstream, old_post, posted_full;
    pcie_rx_queues #(.TLP_W(T),.NT(4),.DEPTH(4),.CPL_DEPTH(4),.POST_CFG_W(133),.ROOT_PORT(ROOT_PORT)) dut(.*);

    logic started=0, excess, reject;
    logic [2:0] used[3], fill[3], debt[3][4], wait_for[3][4];
    logic [2:0] head[3], watched, old;
    logic [1:0] owner;
    function automatic integer capacity(input logic [1:0] c);
        return ROOT_PORT && c==POSTED ? 5 : 4;
    endfunction
    logic [T+10:0] saved, replacement;
    logic [132:0] policy, next_policy;
    wire [2:0] pop;
    // debt counts earlier writes in FIFO order, independent of RAM addresses.
    for (genvar c=0;c<3;c++) begin : model
        localparam int N=capacity(2'(c));
        wire available=used[c]!=0 && (link_up || (ROOT_PORT && c==POSTED)) &&
                       (c!=NONPOSTED || debt[c][0]==0);
        assign pop[c]=available && ready[c];
        wire [2:0] distance=watched>=head[c] ? watched-head[c] : watched-head[c]+N;
        wire occupied=owner==c && watched<N && distance<used[c];
        always_comb if (started) begin
            assert(used[c]<=N && head[c]<N);
            assert(dut.queue[c].count==used[c]);
            assert(dut.queue[c].read_ptr==head[c]);
            assert(dut.queue[c].write_ptr==(int'(head[c])+used[c])%N);
            assert(valid[c]==available);
            if (occupied) begin
                assert(dut.queue[c].mem[watched][T+10:0]==saved);
                if (distance==0 && available) begin
                    assert({dwords[11*c+:11],data[T*c+:T]}==saved);
                    if (c==POSTED) assert(rx_posted_cfg==policy);
                    if (ROOT_PORT && c==NONPOSTED) assert(rx_np_upstream==policy[0]);
                    assert(returned[9*c+:9]==data_credits(saved[31:0]));
                end
            end
        end
        if (c==POSTED) always_comb if (started && occupied)
            assert(dut.queue[c].mem[watched][T+11+:133]==policy);
        if (ROOT_PORT && c==NONPOSTED) always_comb if (started && occupied)
            assert(dut.queue[c].mem[watched][T+11]==policy[0]);
        if (c!=POSTED) begin : size_check
            // Count data DW directly, independently of data-credit rounding.
            wire [9:0] len={saved[17:16],saved[31:24]};
            wire [10:0] payload=!saved[6] ? 0 : len==0 ? 11'd1024 : {1'b0,len};
            wire too_big=payload>(11'd32<<policy[132:130]);
            always_comb if (started && occupied) begin
                assert(dut.queue[c].mem[watched][T+11+int'(ROOT_PORT && c==NONPOSTED)]==too_big);
                if (distance==0 && available) begin
                    assert(rx_oversize[c]==too_big);
                    cover(rst_n && pop[c] && payload==64 && policy[132:130]==1 &&
                          posted_cfg[132:130]==0 && !too_big);
                    cover(rst_n && pop[c] && payload==64 && policy[132:130]==0 &&
                          posted_cfg[132:130]==1 && too_big);
                end
            end
        end
        if (c!=POSTED) for (genvar j=0;j<4;j++) begin : position
            wire [1:0] slot=head[c]+2'(j);
            always_comb if (started && j<used[c]) begin
                assert(debt[c][j]<=used[POSTED]);
                assert(dut.queue[c].prior[slot]==debt[c][j]);
            end
        end
    end

    always_comb begin
        logic [1:0] cls;
        logic [2:0] tail;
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
                else if (!link_up || fill[cls]==capacity(cls)) excess=1;
                else begin
                    tail=(int'(head[cls])+pop[cls]+fill[cls])%capacity(cls);
                    if (cls==owner && tail==watched) begin
                        replacement={sizes[11*i+:11],packets[T*i+:T]};
                        next_policy=posted_cfg;
                        if (cls==NONPOSTED) next_policy[0]=np_route[i];
                    end
                    if (cls!=POSTED) wait_for[cls][fill[cls][1:0]]=fill[POSTED];
                    fill[cls]=fill[cls]+1'b1;
                end
            end
        end
    end

    // Follow a physical slot chosen at reset, even if DL_Down intervenes.
    always_ff @(posedge clk) begin
        started<=1;
        if (!rst_n) begin owner<=watch_queue; watched<=watch_slot; end
        saved<=replacement; policy<=next_policy;
        if (!rst_n) old<=0;
        else if (!link_up) old<=fill[POSTED];
        else if (old!=0) old<=old-pop[POSTED];
        for (int c=0;c<3;c++) begin
            if (!rst_n || (!link_up && !(ROOT_PORT && c==POSTED))) begin
                used[c]<=0; head[c]<=0;
            end else begin
                used[c]<=fill[c]; head[c]<=(head[c]+pop[c])%capacity(2'(c));
                for (int j=0;j<4;j++) debt[c][j]<=wait_for[c][j];
            end
        end
    end
    always_comb if (!started) assume(!rst_n);
    always_comb if (started) begin
        assert(rx_cpl_level==fill[COMPLETION]);
        if (valid[COMPLETION]) assert(rx_cpl_prior==debt[COMPLETION][0]);
        cover(rst_n && pop[COMPLETION] && pop[POSTED] && rx_cpl_prior==1);
        assert(posted_full==(ROOT_PORT && used[POSTED]==5));
        if (ROOT_PORT) begin
            // Two NP packets arrive together with opposite routing decisions
            // while an older write holds their queue. Neither may be dropped.
            cover(rst_n && link_up && used[POSTED]>pop[POSTED] && used[NONPOSTED]==0 &&
                  accept==4'b0011 && np_route[0]!=np_route[1] && fill[NONPOSTED]==2);
            assert(old<=used[POSTED] && dut.queue[0].posted.prior_link==old);
            assert(old_post==(link_up ? old!=0 : used[POSTED]!=0));
            cover(rst_n && !link_up && used[POSTED]==5 && pop[POSTED]);
            cover(rst_n && link_up && old==4 && used[POSTED]==5 && pop[POSTED]);
        end else assert(!old_post);
        assert(overflow==(link_up && excess));
        assert(malformed_tlp==reject);
    end
endmodule
