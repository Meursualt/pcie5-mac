// An EP that started autonomous EQ waits for the first downstream DLLP
// even if the RP withdraws Gen3 on return to Gen1 (Base 5.0, 4.2.3).
module tb_dllp_fallback;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    bit clk, rst_n, upgrade, limited, recover, received_dllp, fail_eq;
    bit enable=1;
    bit [31:0] dllp;
    bit [2:0] gen=1;
    bit [1:0] beat;
    wire [5:0] state;
    wire [3:0] request;
    wire [2:0] target_gen;
    wire detect, link_up, in_l0, stop_stream, tx_enable, hold_dllp;
    wire dl_active, valid, scaled, feature_valid;
    wire [31:0] packet;
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire ts2=request==OS_TS2 || state==CFG_LANE_WAIT || state==CFG_LANE_ACCEPT;
    wire finished=tx_enable && (beat==3 || (gen==1 && request==OS_DATA));
    wire training=request==OS_TS1 || request==OS_TS2;
    wire silent=state==EQ0 && fail_eq;
    wire [7:0] rate={upgrade && gen==1,1'b0,limited ? 5'd3 : 5'd7,1'b0};
    wire [31:0] fields=gen==3 ? (ts2 ? 32'h45454500 : state==EQ0 ? 32'h000c2821 : 32'h00280020) :
                       upgrade && state==RC_CONFIG ? 32'h454545b8 : {4{ts2 ? TS2_ID : TS1_ID}};
    wire [79:0] last_ts={fields,8'd0,rate,8'd32,16'd0,COM};
    wire [3:0] os_kind=state==RC_WAIT ? OS_EIOS : ts2 ? OS_TS2 : OS_TS1;
    wire os_valid=state==RC_WAIT || (finished && training && !silent);
    always #1 clk=!clk;
    always @(posedge clk) begin
        gen<=target_gen;
        beat<=!tx_enable || finished ? 0 : beat+1'b1;
    end
    pcie_ltssm #(.LANES(1),.MAX_GEN(3),.ROOT_PORT(0)) training_ep(
        .clk,.rst_n,.enable,.target_speed(3'd3),.retrain(1'b0),
        .link_disable(1'b0),.hot_reset(1'b0),.dl_active,.recovery_req(upgrade || recover),
        .received_dllp,.hold_dllp,.disable_bypass(1'b1),.auto_speed_disable(1'b1),
        .extended_sync(1'b0),.force_eq(1'b0),.select_deemphasis(1'b0),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'b0),.tx_margin(3'b0),.loop_end(1'b0),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),.clock_request(1'b0),
        .target_pclk(5'(gen-1)),.pclk_rate(5'(gen-1)),.gen,
        .at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready(1'b1),.detect_done(detect),.detected(1'b1),.rx_elec_idle(1'b0),
        .rx_valid(1'b1),.os_valid,.inverted(1'b0),.ts2,.link_pad(polling),
        .lane_pad(polling || state==pcie_pkg::CFG_WIDTH_START),.disable_pair(1'b0),
        .os_kind,.os_tail(4'b0),.run(!silent && training ? 4'd8 : 4'd0),.idles(4'd8),
        .last_ts,.set_start(|tx_enable && beat==0),
        .finished,.stream_paused(stop_stream),.packet_start(1'b0),.sent(request),
        .eq_accepted(1'b1),.setting_error(1'b0),.state,.target_gen,.detect,.tx_enable,
        .link_up,.in_l0,.request,.stop_stream);
    pcie_flow flow(
        .clk,.rst_n,.link_up,.link_disable(1'b0),.in_l0,.tx_enabled(in_l0 && !hold_dllp),
        .feature_enable(1'b1),.extended_sync(1'b0),.pclk_rate(5'(gen-1)),.mps(3'd0),
        .old_post(1'b0),.posted_full(1'b0),.received_tlp(1'b0),.dllp_valid(received_dllp),
        .dllp,.costs(27'd0),.returned(27'd0),.consume(3'd0),.released(3'd0),
        .grant(valid),.valid,.packet,.dl_active,.scaled,.feature_valid);
    task automatic send(input logic [31:0] p);
        dllp=p;
        received_dllp=1;
        @(negedge clk);
        received_dllp=0;
    endtask
    task automatic initialize_vc(input bit use_scale);
        if (use_scale) begin
            send(32'h01000002);
            if (hold_dllp || !valid || packet!==32'h01008002) $fatal(1,"missing Feature ACK");
            send(32'h01008002);
        end
        send(fc_packet(FC1,POSTED,1,8,2'(use_scale),2'(use_scale)));
        send(fc_packet(FC1,NONPOSTED,1,1,2'(use_scale),2'(use_scale)));
        send(fc_packet(FC1,COMPLETION,0,0,2'(use_scale),2'(use_scale)));
        if (!use_scale) @(negedge clk);
        if (hold_dllp || !valid || packet[7:0]!==8'hc0) $fatal(1,"missing InitFC2-P");
        send(fc_packet(FC2,POSTED,1,8,2'(use_scale),2'(use_scale)));
        repeat(2) @(negedge clk);
        if (!dl_active || scaled!==use_scale || feature_valid!==use_scale) $fatal(1,"VC0 startup");
    endtask
    task automatic reconnect(input bit low_rate);
        enable=0; limited=low_rate;
        repeat(3) @(negedge clk);
        if (link_up || dl_active || feature_valid) $fatal(1,"Detect retained previous link");
        enable=1;
        wait(in_l0); @(negedge clk);
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wait(in_l0); @(negedge clk);
        if (!hold_dllp || valid) $fatal(1,"early DLLP before EQ");
        fail_eq=1; upgrade=1;
        wait(state==EQ0); @(negedge clk); upgrade=0;
        // Phase 0 expires. From the next RcvrLock the RP offers only Gen1/2.
        wait(state==RC_EIOS); @(negedge clk); limited=1;
        wait(in_l0); @(negedge clk);
        if (!link_up || gen!=1) $fatal(1,"fallback lost link");
        repeat(8) begin
            if (!hold_dllp || valid) $fatal(1,"EP offered %h before first downstream DLLP",packet);
            @(negedge clk);
        end
        initialize_vc(1);
        $display("PASS EP Gen3 EQ timeout, Gen1 fallback, downstream Feature first and scaled VC0");
        reconnect(1);
        if (hold_dllp || !valid || packet!==32'h01000002) $fatal(1,"Gen2 peer blocked");
        // No DLLP yet. The first Gen3 advertisement arrives in Recovery.
        limited=0; recover=1;
        @(negedge clk); recover=0;
        wait(in_l0); @(negedge clk);
        if (hold_dllp || !valid || packet!==32'h01000002) $fatal(1,"late Gen3 changed initial wait");
        initialize_vc(0);
        // Software enables Gen3 on an active link. Keep the prior handshake.
        fail_eq=0; upgrade=1;
        wait(state==EQ0); @(negedge clk); upgrade=0;
        wait(in_l0); @(negedge clk);
        if (gen!=3 || hold_dllp || !dl_active || !valid || packet[7:6]!=UPDATE)
            $fatal(1,"Gen3 retrain stalled UpdateFC");
        reconnect(0);
        if (!hold_dllp || valid) $fatal(1,"new high rate link skipped wait");
        initialize_vc(0);
        $display("PASS Gen2 startup, Gen3 retrain with UpdateFC, new link waits for InitFC1");
        $finish;
    end
    // Include Phase 0 timeout and the Gen1 settling interval after Detect.
    initial #6300000 $fatal(1,"timeout Gen%0d state=%0d",gen,state);
endmodule
