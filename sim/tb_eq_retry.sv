// EP. Attempt Gen3 with EQ TS2, let Phase 0 expire and fall back to
// Gen1. On the retry only standard TS2 arrive before the speed change.
module tb_eq_retry;
    import pcie_pkg::*;
    bit clk, rst_n, upgrade, retry;
    bit [2:0] gen=1;
    bit [1:0] beat;
    wire [2:0] target_gen;
    wire [5:0] state;
    wire [3:0] request;
    wire [11:0] eq_status;
    wire detect, link_up, in_l0, stop_stream, tx_enable, restore_eq;
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire ts2=request==OS_TS2 || state==CFG_LANE_WAIT || state==CFG_LANE_ACCEPT;
    wire first=state==RC_CONFIG && upgrade && !retry;
    wire finished=tx_enable && (beat==3 || (gen==1 && request==OS_DATA));
    wire listening=gen==3 && state==RC_LOCK && retry && !eq_status[1];
    wire silent=state==EQ0 && !retry;
    bit [3:0] ec_sets;
    wire [7:0] rate=upgrade && gen==1 ? 8'h8e : 8'h0e;
    wire [31:0] fields=gen==1 ? (first ? 32'h454545b8 : {4{ts2 ? TS2_ID : TS1_ID}}) :
                       ts2 ? 32'h45454500 : listening || state==EQ0 ? 32'h000c2821 : 32'h00280020;
    wire [79:0] last_ts={fields,8'd0,rate,8'd32,16'd0,COM};
    wire [3:0] os_kind=state==RC_WAIT ? OS_EIOS : ts2 ? OS_TS2 : OS_TS1;
    wire training=request==OS_TS1 || request==OS_TS2;
    wire os_valid=state==RC_WAIT || (finished && training && !silent);
    wire [3:0] run=listening ? ec_sets : !silent && training ? 8 : 0;
    always #1 clk=!clk;
    always @(posedge clk) begin
        gen<=target_gen;
        beat<=!tx_enable || finished ? 0 : beat+1'b1;
        if (gen==3) upgrade<=0;
        if (listening && os_valid) ec_sets<=ec_sets+1'b1;
        if (retry && gen==3 && !eq_status[1] && restore_eq)
            $fatal(1,"read untrained coefficients");
    end
    pcie_ltssm #(.LANES(1),.MAX_GEN(3),.ROOT_PORT(0)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed(3'd3),.retrain(1'b0),
        .link_disable(1'b0),.hot_reset(1'b0),.dl_active(link_up),.recovery_req(upgrade),
        .received_dllp(1'b0),.disable_bypass(1'b1),.auto_speed_disable(1'b1),
        .extended_sync(1'b0),.force_eq(1'b0),.select_deemphasis(1'b0),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'b0),.tx_margin(3'b0),.loop_end(1'b0),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),.clock_request(1'b0),.target_pclk(5'(gen-1)),
        .pclk_rate(5'(gen-1)),.gen,
        .at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready(1'b1),.detect_done(detect),.detected(1'b1),.rx_elec_idle(1'b0),
        .rx_valid(1'b1),.os_valid,.inverted(1'b0),.ts2,.link_pad(polling),
        .lane_pad(polling || state==pcie_pkg::CFG_WIDTH_START),.disable_pair(1'b0),
        .os_kind,.os_tail(4'b0),.run,.idles(4'd8),.last_ts,.set_start(|tx_enable && beat==0),
        .finished,.stream_paused(stop_stream),
        .packet_start(1'b0),.sent(request),.eq_accepted(1'b1),.setting_error(1'b0),
        .state,.target_gen,.detect,.tx_enable,.link_up,.in_l0,.request,.stop_stream,.eq_status,.restore_eq);
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wait(in_l0); @(negedge clk); upgrade=1;
        wait(state==EQ0); @(negedge clk);
        repeat(3048000) @(negedge clk);
        if (state!=EQ0) $fatal(1,"early Phase 0 timeout");
        @(negedge clk);
        if (state!=RC_EIOS || eq_status[3:0]!=1) $fatal(1,"missing Phase 0 timeout");
        wait(in_l0); @(negedge clk);
        if (!link_up || gen!=1) $fatal(1,"failed to fall back");
        retry=1; upgrade=1;
        wait(gen==3 && state==RC_LOCK); @(negedge clk);
        while (state==RC_LOCK) @(negedge clk);
        if (state!=EQ0 || ec_sets!=8) $fatal(1,"retry state=%0d after %0d EC=01 TS1",state,ec_sets);
        wait(in_l0); @(negedge clk);
        if (!link_up || gen!=3 || eq_status[3:0]!=3) $fatal(1,"retry result");
        $display("PASS EP Gen3 Phase 0 12 ms, Gen1 fallback, standard TS2, eight EC=01, Gen3 L0");
        $finish;
    end
    initial #6200000 $fatal(1,"timeout Gen%0d state=%0d",gen,state);
endmodule
