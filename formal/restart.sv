// Check the receive window across repeated link failures. The sender
// consumes only credits observed in transmitted VC0 DLLPs. The receiver
// may stall at any time, including while the link is down.
module proof_restart #(parameter int PAYLOAD=4096) (
    input logic clk, rst_n, link_up, link_disable, in_l0, feature_enable,
    input logic send_fc, drop_fc, send_write, send_cpl, take_write, dllp_valid,
    input logic [31:0] dllp,
    input logic [$clog2(PAYLOAD/4)-1:0] size_m1
);
    import pcie_dl_pkg::*;
    localparam int T=8*PAYLOAD+160, N=5, UNIT=PAYLOAD/16;
    logic started=0;
    wire dl_up, dl_active, valid, old_post, posted_full, overflow;
    wire [2:0] heads;
    wire [26:0] returned;
    wire [31:0] packet;
    wire grant=valid && send_fc;
    wire pop=heads[0] && take_write;
    wire [10:0] words=11'(size_m1)+1'b1;
    wire [8:0] units=9'(size_m1>>2)+1'b1;
    wire [31:0] header={words[7:0],6'd0,words[9:8],16'h0040};
    wire [7:0] ph={packet[13:8],packet[23:22]};
    wire [11:0] pd={packet[19:16],packet[31:24]};
    logic announced;
    logic [7:0] granted_h, spent_h;
    logic [11:0] granted_d, spent_d;
    wire [7:0] free_h=granted_h-spent_h;
    wire [11:0] free_d=granted_d-spent_d;
    wire accept=announced && dl_up && in_l0 && send_write && free_h>0 && free_d>=units;
    wire cpl=dl_active && in_l0 && !send_write && send_cpl;
    wire [2:0] rx_cpl_prior;

    pcie_rx_queues #(.ROOT_PORT(1),.NT(1),.DEPTH(4),.CPL_DEPTH(2),.TLP_W(T)) rx(
        .clk,.rst_n,.link_up(dl_up),.accept(accept || cpl),
        .packets(cpl ? T'(8'h0a) : T'(header)),.sizes(cpl ? 11'd3 : words+11'd3),
        .posted_cfg(1'b0),.rx_posted_cfg(),.valid(heads),.ready({2'b10,take_write}),.rx_cpl_prior,
        .data(),.dwords(),.returned,.old_post,.posted_full,.overflow,.malformed_tlp());
    pcie_flow #(.RX_DEPTH(4),.MAX_PAYLOAD(PAYLOAD)) fc(
        .clk,.rst_n,.link_up,.link_disable,.in_l0,.tx_enabled(in_l0),.feature_enable,.extended_sync(1'b0),
        .pclk_rate(5'd0),.mps(3'd0),.dllp_valid,.dllp,.received_tlp(accept || cpl),
        .old_post,.posted_full,.consume('0),.released({heads[2],1'b0,pop}),.costs('0),.returned,
        .grant,.credit_ok(),.valid,.dl_up,.dl_active,.scaled(),.feature_valid(),
        .fc_error(),.have_fc(),.remote_features(),.packet);

    // The sender may miss any number of DLLPs. Latch the first
    // InitFC1/2-P it sees and subsequently only received UpdateFC-P.
    wire initial_p=packet[7:0]==8'h40;
    wire second_p=packet[7:0]==8'hc0;
    wire update_p=packet[7:0]==8'h80;
    always_ff @(posedge clk) begin
        started<=1;
        if (!rst_n || !link_up) begin announced<=0; granted_h<=0; granted_d<=0; end
        else if (grant && !drop_fc && (announced ? update_p : initial_p || second_p)) begin
            announced<=1;
            granted_h<=ph;
            granted_d<=pd;
        end
        if (!rst_n || !dl_up) begin spent_h<=0; spent_d<=0; end
        else if (accept) begin spent_h<=spent_h+1'b1; spent_d<=spent_d+units; end
    end

    // Recount the physical entries, excluding the prefix from older links.
    wire [2:0] level=rx.posted_level;
    wire [2:0] head=rx.queue[0].read_ptr;
    wire [2:0] prior=rx.queue[0].posted.prior_link;
    wire [2:0] current=level-prior;
    // An always-ready requester sees the entire Posted prefix, including
    // retained writes from older links, before this cycle's write retires.
    logic pending;
    logic [2:0] ahead;
    always_ff @(posedge clk) begin
        pending<=rst_n && cpl;
        ahead<=level-pop;
    end
    wire [11:0] sum[0:N];
    assign sum[0]=0;
    for (genvar i=0;i<N;i++) begin : slots
        wire [2:0] rank=head<=i ? i-head : i+N-head;
        wire [31:0] h=rx.queue[0].mem[i][31:0];
        wire [10:0] length=rx.queue[0].mem[i][T+:11]-11'd3;
        wire [8:0] cost=9'((length+3)>>2);
        assign sum[i+1]=sum[i]+(rank<level && rank>=prior ? cost : 0);
        always_comb if (started && rank<level) begin
            assert(length>=1 && length<=PAYLOAD/4);
            assert(h=={length[7:0],6'd0,length[9:8],16'h0040});
            if (rank==0) assert(returned[8:0]==cost);
        end
    end
    wire [11:0] current_d=sum[N];
    wire [7:0] expected_h=spent_h-current+(prior!=0 ? 1 : 4);
    wire [11:0] expected_d=spent_d-current_d+(prior!=0 ? UNIT : 4*UNIT);

    always_comb if (!started) assume(!rst_n);
    always_comb if (started) begin
        assert(fc.state<=4 && fc.cls<=2);
        assert(level<=N && prior<=level && head<N);
        assert(rx.queue[2].count==pending);
        assert(rx.queue[2].write_ptr==(rx.queue[2].read_ptr ^ pending));
        assert(heads[2]==(dl_up && pending));
        if (heads[2]) assert(rx_cpl_prior==ahead);
        assert(rx.queue[0].count==level && rx.queue[0].write_ptr==(int'(head)+level)%N);
        assert(!overflow);
        assert(free_h<=4 && free_d<=4*UNIT);
        if (!announced) assert(granted_h==0 && granted_d==0 && spent_h==0 && spent_d==0);
        if (fc.state<=1) begin
            assert(!announced && fc.cls==0 && !fc.sent_set);
            assert(!fc.restart);
        end
        if (fc.state<=2) begin
            assert(prior==level);
            assert(spent_h==0 && spent_d==0);
            assert(fc.pool[0].freed_h==0 && fc.pool[0].freed_d==0);
            if (announced) assert(granted_h==(fc.restart ? 1 : 4) && granted_d==UNIT*granted_h);
            if (announced || fc.cls!=0 || fc.sent_set) begin
                if (level!=0) assert(fc.restart);
                assert(level<N);
            end
        end else begin
            assert({1'b0,free_h}+current<=(prior!=0 ? 1 : 4));
            assert({1'b0,free_d}+current_d<=(prior!=0 ? UNIT : 4*UNIT));
            assert(fc.pool[0].freed_h[7:0]+current==spent_h);
            assert(fc.pool[0].freed_d[11:0]+current_d==spent_d);
            // FC_INIT1 cannot finish until one physical position is free.
            assert(prior<N);
            if (prior!=0) assert(fc.restart);
            if (!announced) assert(current==0);
        end
        if (dl_up) assert({1'b0,free_h}+level<=N);
        if (valid && (initial_p || second_p || update_p)) begin
            assert(packet[15:14]<=1 && packet[21:20]<=1);
            if (initial_p) begin
                assert(ph==(level!=0 || fc.restart ? 1 : 4) && pd==UNIT*ph);
                assert(level+ph<=N);
            end else begin
                assert(ph==expected_h && pd==expected_d);
            end
        end
        if (rst_n) begin
            cover(grant && !drop_fc && second_p && !announced);
            cover(dl_active && prior==4 && accept && units==UNIT);
            cover(heads[2] && prior==4 && rx_cpl_prior==5 && pop);
            cover(!link_up && level==5 && pop);
            cover(dl_active && prior==0 && fc.restart && update_p && grant && current!=0);
            cover(dl_active && free_h==0 && pop && grant && update_p && current==4);
        end
    end
endmodule
