// A training partner that can withdraw a speed, withhold idle, or
// acknowledge a directed Hot Reset. Uses the real LTSSM timeout counters.
module tb_recovery;
    import pcie_pkg::*;
    bit clk, rst_n, retrain, dl_active, hot_reset, idle_ok=1, pause_grant, acknowledge;
    bit [2:0] target_speed=1, gen=1;
    bit [4:0] offered=7;
    bit peer_change, peer_auto, abort_cfg, recovery_req;
    wire [1:0] bw_event;
    int managed, autonomous;
    wire [5:0] state;
    wire [3:0] request;
    wire [2:0] target_gen;
    wire [7:0] rates, control;
    wire link_up, in_l0, detect, stop_stream, tx_enable;
    wire [4:0] pclk_rate=5'(gen-1);
    wire ts2=state==POLL_CONFIG || state==CFG_COMPLETE || state==RC_CONFIG;
    wire both=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire lane_pad=both || state==CFG_WIDTH_START || state==CFG_WIDTH_ACCEPT;
    wire drop=abort_cfg && state==RC_CONFIG;
    wire train=tx_enable && state!=L0 && state!=RC_IDLE && state!=CFG_IDLE && !drop;
    wire [7:0] peer_control=state==HOT_RESET && acknowledge ? 8'h01 : 8'h00;
    wire [7:0] peer_rates={rates[7] || peer_change,peer_auto,offered,1'b0};
    wire [1:0] ec=state==EQ1 ? 1 : state==EQ2 || state==EQ3 ? 3 : 0;
    wire [79:0] ts={30'b0,ec,peer_control,peer_rates,32'h0};
    bit [1:0] beat;
    wire finished=tx_enable && (beat==3 || (request==OS_DATA && gen<3));
    always #5 clk=!clk;
    always @(posedge clk) begin
        gen<=target_gen;
        beat<=!tx_enable || finished ? 0 : beat+1'b1;
        if (!rst_n) begin managed=0; autonomous=0; end
        else begin
            if (bw_event[0]) managed++;
            if (bw_event[1]) autonomous++;
        end
    end
    pcie_ltssm #(.LANES(1),.ROOT_PORT(1)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed,.retrain,.link_disable(1'b0),.hot_reset,
        .dl_active,.recovery_req,.bw_event,.disable_bypass(1'b1),.auto_speed_disable(1'b0),
        .extended_sync(1'b0),.force_eq(1'b0),.select_deemphasis(1'b0),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'd0),.tx_margin(3'd0),.loop_end(1'b0),
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),
        .pclk_rate,.gen,.pipe_ready(1'b1),.detect_done(detect),.detected(1'b1),
        .rx_elec_idle(1'b0),.rx_valid(1'b1),.os_valid(train || drop),.inverted(1'b0),.ts2,
        .link_pad(both),.lane_pad,.os_kind(drop ? pcie_pkg::OS_EIOS :
            ts2 ? pcie_pkg::OS_TS2 : pcie_pkg::OS_TS1),
        .run(train ? 4'd8 : 4'd0),.idles(idle_ok ? 4'd8 : 4'd0),.last_ts(ts),
        .finished,.stream_paused(pause_grant),.packet_start(1'b0),.sent(request),.eq_accepted(1'b1),
        .received_dllp(1'b0),.setting_error(1'b0),.state,.target_gen,.detect,.tx_enable,
        .link_up,.in_l0,.request,.rates,.control,.stop_stream);
    task automatic restart;
        rst_n=0; idle_ok=1; offered=7; dl_active=0;
        target_speed=1; pause_grant=0;
        repeat(3) @(negedge clk); rst_n=1;
        wait(in_l0); @(negedge clk);
    endtask
    task automatic train_again;
        retrain=1; @(negedge clk); retrain=0;
        pause_grant=1; @(negedge clk); pause_grant=0;
    endtask
    initial begin
        restart();
        idle_ok=0; train_again();
        wait(state==RC_IDLE);
        wait(state==RC_LOCK);
        wait(state==RC_IDLE);
        wait(state!=RC_IDLE);
        if (state!=DET_QUIET || link_up) $fatal(1,"unbounded idle retry");
        restart();
        train_again();
        wait(state==RC_CONFIG); offered=1;
        wait(in_l0); @(negedge clk); dl_active=1; target_speed=3;
        repeat(32) begin
            @(negedge clk);
            if (!in_l0) $fatal(1,"stale Data Rate Identifier");
        end
        restart();
        target_speed=3; dl_active=1; pause_grant=1;
        wait(gen==3 && in_l0); @(negedge clk);
        if (managed || autonomous!=1) $fatal(1,"hardware autonomous speed");
        peer_change=1; peer_auto=1; offered=3; recovery_req=1;
        @(negedge clk); recovery_req=0;
        wait(state==RC_LOCK); @(negedge clk);
        // A command during Recovery must not alter an ongoing TS exchange.
        target_speed=5;
        while (state==RC_LOCK || state==RC_CONFIG) begin
            if (rates[5:1]!=7) $fatal(1,"unstable rate mask");
            @(negedge clk);
        end
        peer_change=0; peer_auto=0;
        wait(gen==2 && in_l0); @(negedge clk);
        if (managed || autonomous!=2) $fatal(1,"peer autonomous speed");
        abort_cfg=1; recovery_req=1; @(negedge clk); recovery_req=0;
        wait(state==RC_EIOS); @(negedge clk); abort_cfg=0;
        wait(gen==1 && in_l0); @(negedge clk);
        if (managed!=1 || autonomous!=2) $fatal(1,"reliability downshift");
        restart();
        target_speed=3; dl_active=1; pause_grant=1;
        wait(gen==3 && in_l0); @(negedge clk);
        pause_grant=0; idle_ok=0;
        train_again();
        wait(state==RC_IDLE && request==OS_DATA);
        repeat(5) @(negedge clk);
        hot_reset=1;
        repeat(3) @(negedge clk);
        if (!stop_stream || !link_up || request!=OS_DATA) $fatal(1,"late reset skipped EDS");
        pause_grant=1; @(negedge clk); pause_grant=0;
        if (state!=HOT_RESET || link_up || !control[0]) $fatal(1,"hot reset entry");
        acknowledge=1;
        repeat(12) @(negedge clk);
        if (state!=HOT_RESET) $fatal(1,"reset released while directed");
        hot_reset=0;
        wait(state==DET_QUIET);
        $display("PASS recovery: bounded idle retry, new speed mask, late directed EDS and Hot Reset");
        $finish;
    end
    initial #3000000 $fatal(1,"timeout state=%0d gen=%0d",state,gen);
endmodule
