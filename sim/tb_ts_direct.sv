// Direct requests are made on a physical lane. Exercise address changes
// across a pair and keep the stricter in-state Hot Reset matching rule.
module tb_ts_direct #(parameter int G=1);
    import pcie_pkg::*;
    bit clk, rst_n, recover, upgrade, inject, valid, pad, alt, skip;
    bit [2:0] gen=1, command;
    bit [1:0] beat;
    bit [7:0] link_no, lane_no;
    wire [5:0] state;
    wire [2:0] target_gen;
    wire [3:0] request, run;
    wire [7:0] control;
    wire detect, in_l0, link_up, tx_enable, clear_runs, stop_stream;
    wire ts2, link_pad, lane_pad, disable_pair;
    wire [79:0] last_ts;
    wire finished=tx_enable && (beat==3 || (gen==1 && request==OS_DATA));
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire auto_ts2=request==OS_TS2 || state==CFG_LANE_WAIT || state==CFG_LANE_ACCEPT;
    wire second=!inject && auto_ts2;
    wire eios=state==RC_WAIT;
    wire os_valid=inject ? valid : eios || (finished && (request==OS_TS1 || request==OS_TS2));
    wire [3:0] os_kind=eios ? OS_EIOS : skip ? OS_SKP : second ? OS_TS2 : OS_TS1;
    wire [7:0] rate={upgrade && gen==1,1'b0,rate_mask(G[2:0]),1'b0};
    wire [31:0] fields=gen==1 ? (second ? (upgrade ? 32'h454545a0 : {4{TS2_ID}}) :
                              alt ? 32'h4a4a4aa0 : {4{TS1_ID}}) :
                       second ? 32'h45454500 : state==EQ0 ? 32'h000c2821 :
                       alt ? 32'h07210020 : 32'h80280020;
    wire [79:0] ts={fields,5'b0,command,rate,8'd32,lane_no,link_no,gen==1 ? COM : second ? TS2 : TS1};
    always #1 clk=!clk;
    always @(posedge clk) begin
        gen<=target_gen;
        if (gen==3) upgrade<=0;
        beat<=!tx_enable || finished ? 0 : beat+1'b1;
    end
    pcie_ts_watch watch(
        .clk,.rst_n,.clear(clear_runs),.legacy(gen<3),.check_retimers(1'b0),.state,
        .os_valid,.inverted(1'b0),.pad_link(polling),
        .pad_lane(inject ? pad : polling || state==pcie_pkg::CFG_WIDTH_START),
        .os_kind,.ts,.keep(4'b0),.run,.ts2,.link_pad,.lane_pad,.disable_pair,.last(last_ts));
    pcie_ltssm #(.LANES(1),.MAX_GEN(G)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed(G[2:0]),.retrain(1'b0),.link_disable(1'b0),
        .hot_reset(1'b0),.dl_active(link_up),.recovery_req(recover),.received_dllp(1'b0),
        .disable_bypass(1'b1),.auto_speed_disable(1'b0),.extended_sync(1'b0),.force_eq(1'b0),
        .select_deemphasis(1'b0),.enter_compliance(1'b0),.modified_compliance(1'b0),
        .compliance_sos(1'b0),.compliance_preset(4'd0),.tx_margin(3'b0),.loop_end(1'b0),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),.clock_request(1'b0),.target_pclk(5'(gen-1)),
        .pclk_rate(5'(gen-1)),.gen,
        .at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready(1'b1),.detect_done(detect),.detected(1'b1),.rx_elec_idle(1'b0),
        .rx_valid(1'b1),.os_valid,.inverted(1'b0),.ts2,.link_pad,.lane_pad,.disable_pair,
        .os_kind,.os_tail(4'b0),.run,.idles(inject ? 4'd0 : 4'd8),.last_ts,.set_start(|tx_enable && beat==0),.finished,
        .stream_paused(stop_stream),.packet_start(1'b0),.sent(request),.eq_accepted(1'b1),
        .setting_error(1'b0),.state,.target_gen,.detect,.tx_enable,.link_up,.in_l0,.clear_runs,
        .request,.stop_stream,.control);
    task automatic send(input bit [2:0] cmd, input bit [7:0] link, lane, input bit other);
        command=cmd; link_no=link; lane_no=lane; pad=lane==PAD; alt=other;
        valid=1; @(negedge clk); valid=0;
        repeat(3) @(negedge clk);
    endtask
    task automatic direct(input bit early, input bit [2:0] cmd, input bit [5:0] goal);
        bit [5:0] source;
        source=early ? CFG_WIDTH_START : RC_IDLE;
        rst_n=0; inject=0; command=0; link_no=0; lane_no=0; alt=0;
        repeat(3) @(negedge clk); rst_n=1;
        if (!early) begin
            wait(in_l0); @(negedge clk);
            upgrade=G==3; recover=1; @(negedge clk); recover=0;
        end
        wait(state==source); @(negedge clk); inject=1;
        if (early) begin
            send(0,2,PAD,0); send(0,1,PAD,0);
            if (state!=source) $fatal(1,"different offers formed a numbered pair");
        end
        // Neither a different directive nor a different symbol 6/9
        // qualifies. A single SKP between the matching requests is fine.
        send(cmd==2 ? 4 : 2,0,0,0);
        send(cmd,0,0,1);
        send(cmd,1,cmd==0 ? PAD : 1,0);
        if (state!=source) $fatal(1,"premature command %0d",cmd);
        skip=1; valid=1; @(negedge clk); valid=0; skip=0;
        send(cmd,0,cmd==0 ? PAD : 0,0);
        repeat(4) @(negedge clk);
        if (state!=goal || (goal==HOT_RESET && !control[0]) || (goal==DISABLED && !control[1]))
            $fatal(1,"Gen%0d from %0d command %0d expected %0d got %0d",gen,source,cmd,goal,state);
        if (goal==HOT_RESET) begin
            send(1,1,1,0); send(1,0,0,0);
            if (run!=1) $fatal(1,"foreign number acknowledged");
            send(1,0,0,0);
            if (run!=2) $fatal(1,"matching pair missing");
        end
    endtask
    initial begin
        direct(0,1,HOT_RESET);
        direct(0,2,DISABLED);
        direct(0,0,CFG_WIDTH_START);
        direct(0,4,G==1 ? LB_ACTIVE : LB_ENTRY);
        if (G==1) begin direct(1,2,DISABLED); direct(1,4,LB_ACTIVE); end
        $display("PASS Gen%0d direct TS1 pairs, separate offers and Hot Reset responses",G);
        $finish;
    end
    initial #70000 $fatal(1,"timeout state=%0d gen=%0d",state,gen);
endmodule
