// A partner drives a live Link through Recovery into Configuration
// twice. Higher-numbered physical lanes acquire new logical numbers.
module tb_rewidth #(parameter bit FOREIGN=0, parameter int G=1, GAP=0);
    import pcie_pkg::*;
    bit clk, rst_n, recovery_req, autonomous;
    bit [3:0] candidates=15;
    bit [2:0] gen=1;
    wire [2:0] target_gen;
    wire [7:0] rates;
    wire [5:0] state;
    wire [3:0] request, tx_enable, active;
    wire [4:0] link_width;
    wire [31:0] lane_id;
    wire [11:0] seed_index;
    wire [1:0] bw_event;
    wire detect, link_up, in_l0;
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    bit connected, inserted;
    int train_sets, delays;
    bit checking_gap, resume;
    bit [3:0] pulse;
    wire gap_l0=checking_gap && in_l0;
    wire gap_cfg=checking_gap && state==RC_CONFIG;
    wire resize=state==RC_CONFIG && connected && !checking_gap;
    wire offers=state==CFG_WIDTH_START || state==CFG_WIDTH_ACCEPT;
    wire second=state==POLL_CONFIG || state==CFG_COMPLETE || (state==RC_CONFIG && (!connected || resume));
    wire [1:0] ec=state==EQ1 ? 1 : state==EQ2 || state==EQ3 ? 3 : 0;
    // A silent lane stays silent while the RP tries an initial number.
    wire numbering=state==CFG_LANE_WAIT || state==CFG_LANE_ACCEPT;
    wire [3:0] participants=offers ? candidates : request==OS_DATA ? 0 :
                            numbering ? active & candidates : active;
    wire [319:0] last_ts;
    wire [15:0] runs;
    bit [1:0] beat;
    bit [1:0] events;
    wire insert=gen>=3 && state==CFG_LANE_ACCEPT && train_sets==32 && !inserted;
    wire [3:0] sent=insert ? OS_EIEOS : request;
    wire finished=|tx_enable && (beat==3 || (sent==OS_DATA && gen<3));
    wire [3:0] partner=gap_l0 ? OS_SKP : state==RC_WAIT ? OS_EIOS :
                         insert ? OS_EIEOS : second ? OS_TS2 : OS_TS1;
    wire [3:0] visible=gap_l0 || gap_cfg ? pulse : state==RC_WAIT ? 4'hf : participants;
    always #5 clk=!clk;
    for (genvar i=0;i<4;i++) begin : peer
        wire [7:0] number=FOREIGN && connected && state==RC_LOCK ? 8'(i+32) : lane_id[8*i+:8];
        assign last_ts[80*i+:80]={30'b0,ec,8'b0,rates[7],autonomous,rate_mask(G[2:0]),1'b0,
                                  8'd32,number,8'b0,COM};
        assign runs[4*i+:4]=(gap_cfg ? pulse[i] : participants[i]) ? 8 : 0;
    end
    always @(posedge clk) begin
        beat<=!tx_enable || finished ? 0 : beat+1'b1;
        gen<=target_gen;
        if (in_l0 && gen==G) connected<=1;
        if (state!=CFG_LANE_ACCEPT) begin
            if (state==CFG_LANE_WAIT && train_sets!=0) begin
                if (train_sets!=(G>=3 ? 35 : 3) || inserted!=(G>=3))
                    $fatal(1,"renumbered after %0d TS1, EIEOS=%b",train_sets,inserted);
                delays++;
            end
            train_sets<=0; inserted<=0;
        end else if (finished) begin
            if (insert) inserted<=1;
            else if (sent==OS_TS1) train_sets<=train_sets+1;
        end
        if (connected && !link_up && !(FOREIGN && state==DET_QUIET)) $fatal(1,"LinkUp dropped");
        if (connected && |bw_event) begin
            if (events) $fatal(1,"repeated change");
            events<=bw_event;
        end
    end
    wire stop_stream;
    pcie_ltssm #(.LANES(4),.ROOT_PORT(1)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed(G[2:0]),.retrain(1'b0),.link_disable(1'b0),
        .hot_reset(1'b0),.dl_active(link_up),.recovery_req,.received_dllp(1'b0),
        .disable_bypass(1'b1),.auto_speed_disable(1'b0),.extended_sync(1'b0),
        .force_eq(1'b0),.select_deemphasis(1'b0),.enter_compliance(1'b0),
        .modified_compliance(1'b0),.compliance_sos(1'b0),.compliance_preset(4'd0),
        .tx_margin(3'd0),.loop_end(4'd0),.pm_rx_pending(1'b0),.framing_error(1'b0),
            .enter_sleep(1'b0),.enter_l2(1'b0),
        .wake_link(1'b0),.clock_request(1'b0),.target_pclk(5'(gen-1)),
        .pclk_rate(5'(gen-1)),.gen,.target_gen,.rates,.at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready(1'b1),
        .detect_done(detect),.detected(4'hf),.rx_elec_idle(4'd0),.rx_valid(4'hf),
        .os_valid(visible),.disable_pair(4'b0),.inverted(4'd0),.ts2({4{second}}),
        .link_pad({4{polling || resize}}),.lane_pad({4{polling || resize || offers}}),
        .os_tail(16'b0),.os_kind({4{partner}}),.run(runs),.idles(4'd8),
        .last_ts,.set_start(|tx_enable && beat==0),
        .finished,.stop_stream,.stream_paused(stop_stream),.packet_start(1'b1),.sent,
        .eq_accepted(4'hf),.setting_error(4'd0),.state,.detect,.tx_enable,
        .request,.link_up,.in_l0,.active,.link_width,.lane_id,.seed_index,.bw_event);

    task automatic narrow(input logic [3:0] proposal, mask, input bit automatic_change);
        logic [3:0] previous;
        previous=active; candidates=proposal; events=0;
        autonomous=automatic_change; recovery_req=1; @(negedge clk); recovery_req=0;
        wait(state==CFG_WIDTH_START); @(negedge clk);
        if (tx_enable!==previous) $fatal(1,"reactivated excluded lanes");
        wait(in_l0); @(negedge clk);
        if (active!==mask || link_width!=$countones(mask) || tx_enable!==mask ||
            lane_id[31:24]!==8'(link_width-1) || seed_index!==12'o3210 ||
            events!==(automatic_change ? 2 : 1))
            $fatal(1,"active %b width %0d ids %h seeds %o cause %b",active,link_width,lane_id,seed_index,events);
        repeat(16) begin
            @(negedge clk);
            if (!in_l0 || active!==mask) $fatal(1,"lost negotiated width");
        end
    endtask
    // All but the last active Lane continue sending SKP in L0 or
    // matching TS1 in Recovery.RcvrCfg. The last Lane may be skewed.
    task automatic silence(input logic [5:0] phase, input int limit);
        pulse=active;
        @(negedge clk);
        pulse=active & 4'b0111;
        repeat(limit-1) @(negedge clk);
        if (state!=phase) $fatal(1,"short activity window in %0d",phase);
        pulse=4'b1000;
        @(negedge clk);
        if (state!=phase) $fatal(1,"missed last-cycle Lane activity");
        pulse=active & 4'b0111;
        repeat(limit-1) @(negedge clk);
        if (state!=phase) $fatal(1,"did not renew %0d",phase);
        if (phase==RC_CONFIG && GAP==2) resume=1;
        @(negedge clk);
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wait(in_l0 && gen==G); @(negedge clk);
        if (events || active!=15 || seed_index!=12'o3210) $fatal(1,"initial x4");
        if (GAP!=0) begin
            if (GAP==2) narrow(4'b1100,4'b1100,1);
            events=0; checking_gap=1;
            silence(L0,8128<<(G-1));
            if (state!=RC_EXIT) $fatal(1,"missing SKP masked by another Lane");
            wait(state==RC_CONFIG); @(negedge clk);
            silence(RC_CONFIG,G<=2 ? 32 : 254000<<(G-1));
            if (GAP==2 || G==1) begin
                if (state!=RC_CONFIG) $fatal(1,"unexpected speed fallback");
                resume=1; pulse=active;
                wait(in_l0); @(negedge clk);
                if (active!=(GAP==2 ? 4'b1100 : 4'b1111) || gen!=G) $fatal(1,"valid recovery changed Link");
            end else begin
                if (state!=RC_EIOS) $fatal(1,"missing training masked by another Lane");
                resume=1; pulse=active;
                wait(in_l0); @(negedge clk);
                if (gen!=1 || !link_up) $fatal(1,"failed fallback");
            end
            $display("PASS Gen%0d lane silence x%0d, last-cycle SKP and TS%0d, restored Gen%0d",
                     G,link_width,GAP,gen);
            $finish;
        end
        if (FOREIGN) begin
            recovery_req=1; @(negedge clk); recovery_req=0;
            wait(state==RC_LOCK); @(negedge clk);
            repeat(1524000<<(G-1)) begin
                if (state!=RC_LOCK || !link_up) $fatal(1,"early exit %d",state);
                @(negedge clk);
            end
            @(negedge clk);
            if (state!==(G==1 ? DET_QUIET : RC_EIOS) || link_up!==(G>1) || |events)
                $fatal(1,"accepted unrelated lanes");
            $display("PASS foreign lane numbers discarded after 24 ms without a bandwidth event");
            $finish;
        end
        narrow(4'b1100,4'b1100,1);
        narrow(4'b1011,4'b1000,0);
        if (delays!=2 || gen!=G) $fatal(1,"width negotiation count or speed");
        $display("PASS Gen%0d x4 to x2 to x1: both delays, link continuity, seeds, inactive lanes and bandwidth events",G);
        $finish;
    end
    initial #(16000000<<(G-1)) $fatal(1,"width change timeout state %0d",state);
endmodule
