// EP Gen3 x2. A plain speed return restores an explicit Phase 3 FIR.
// Eight EC=01 TS1s then require fresh Phase 0 presets (Base 5.0 pp342,353).
module tb_eq_return #(parameter int W=32);
    timeunit 1ps;
    timeprecision 1ps;
    import pcie_pkg::*;
    localparam logic [17:0] FIR={6'd7,6'd30,6'd3}, P6={6'd0,6'd35,6'd5}, P4={6'd0,6'd40,6'd0};
    bit clk, rst_n, redo;
    bit [2:0] goal=1;
    wire [3:0] rate, power_down, target_power, offset, sent, tx_header;
    wire [2:0] gen=rate[2:0]+1'b1;
    wire [4:0] pclk_rate, timer_pclk;
    wire [1:0] idle, detected, probe, ack, pad_link, pad_lane;
    wire [7:0] link_id, rates, control;
    wire [15:0] lane_id;
    wire [2*W-1:0] tx_data;
    wire [61:0] tx_eq;
    wire force_exit, reset_interval, step, ready, detect_done, switch_clk, finished;
    bit [3:0] prior_rate, prior_power=2;
    int phase3_sets, lock_sets;
    wire [2:0] target_gen, proposed_gen;
    wire [5:0] state, rx_preset_gen;
    wire [3:0] request;
    wire [1:0] tx_enable, active, ts2, link_pad, lane_pad, accepted, setting_error, eval_req;
    wire [7:0] run;
    wire [159:0] last_ts;
    wire detect, link_up, in_l0, stop_stream, clear_runs, restore_eq, restart_eq;
    wire change=goal!=gen;
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire secondary=request==OS_TS2 || state==CFG_LANE_WAIT || state==CFG_LANE_ACCEPT;
    wire start_ts1=step && offset==0 && sent==OS_TS1;
    wire [3:0] kind=state==RC_WAIT ? OS_EIOS : secondary ? OS_TS2 : OS_TS1;
    wire [7:0] offer=change ? (goal==1 ? 8'h82 : 8'h8e) : 8'h0e;
    wire listening=redo && gen==3 && state==RC_LOCK && phase3_sets==0;
    bit os_valid, pl, pn, crossed, launched;
    bit [3:0] os_kind;
    wire [1:0] arrival={os_valid && (!listening || lock_sets!=0),os_valid};
    always #(rst_n ? 8000>>timer_pclk : 2000) clk=!clk;
    pcie_pipe #(.LANES(2),.PIPE_WIDTH(W),.HANDSHAKE_ALL_RATES(1)) pipe_ctl(
        .clk,.rst_n,.target_gen,.target_power,.detect,.tx_enable,.power_down,.rate,
        .phy_status({2{!rst_n || prior_power!=power_down || |probe || |ack}}),
        .pclk_change_ok({2{prior_rate!=rate}}),.pclk_change_ack(ack),.clock_request(switch_clk),
        .clock_switched(switch_clk),.rx_status(6'b011011),.tx_detect_rx(probe),.detected,.detect_done,
        .pclk_rate,.timer_pclk,.ready,.tx_elec_idle(idle),.tx_step(step));
    pcie_phy_tx #(.LANES(2),.PIPE_WIDTH(W)) tx(
        .clk,.rst_n,.step,.state,.gen,.idle,.request,.force_exit,.reset_interval,
        .in_stream(in_l0 || stop_stream),.stop_stream,.stream_paused(stop_stream && finished),
        .link_id,.n_fts(8'd32),.rates,.control,.pad_link,.pad_lane,.lane_id,
        .eq(tx_eq),.margin(30'd0),.test_preset(8'd0),.pattern_status(16'd0),.jitter(2'd0),
        .loop_noise(2'd0),.modified(1'b0),.sos(1'b0),.seed_index(6'd8),.disable_scramble(1'b0),
        .precode(1'b0),.stream_data({2*W{1'b0}}),.stream_k({W/4{1'b0}}),
        .tx_data,.tx_header,.block_offset(offset),.finished,.sent);
    always @(posedge clk) begin
        prior_rate<=rate;
        prior_power<=power_down;
        // Registered parser events. Lane 1 acquires alignment one set later.
        os_valid<=state==RC_WAIT || (finished && (sent==OS_TS1 || sent==OS_TS2));
        os_kind<=kind;
        pl<=polling;
        pn<=polling || state==CFG_WIDTH_START;
        if (listening && os_valid) lock_sets<=lock_sets+1;
        if (start_ts1) launched<=listening;
        if (launched && finished && sent==OS_TS1 && state==EQ0) crossed<=1;
        if (gen==1) phase3_sets<=0;
        else if (state==EQ3 && finished && sent==OS_TS1) phase3_sets<=phase3_sets+1;
    end
    for (genvar i=0;i<2;i++) begin : lane
        localparam logic [3:0] HINT=i ? 15 : 6;
        localparam logic [17:0] START=i ? P4 : P6;
        wire [30:0] eq;
        wire [17:0] taps;
        wire [127:0] symbols;
        logic [79:0] ts;
        always @(posedge clk) ts<=symbols[79:0];
        assign tx_eq[31*i+:31]=eq;
        logic [30:0] remote;
        always @* begin
            remote=0;
            if (gen==1 && change && !redo && state==RC_CONFIG)
                remote[7:0]={1'b1,HINT,3'b0};
            else if (gen==3 && !secondary) begin
                remote[6:3]=4;
                remote[21:16]=40;
                if (listening || state==EQ0) begin
                    remote[1:0]=1; remote[13:8]=40; remote[21:16]=12;
                end else if (state==EQ1 || state==EQ2) remote[1:0]=2;
                else if (state==EQ3 && phase3_sets<72) begin
                    remote[2:0]=3'b111; // Request a longer PRBS in Phase 3.
                    {remote[29:24],remote[21:16],remote[13:8]}=FIR;
                end
            end
        end
        pcie_os_tx peer(.gen,.kind,.eq(remote),.link_id(8'd0),.lane_id(8'(i)),
            .n_fts(8'd32),.rates(offer),.control(8'b0),.pad_link(polling),
            .pad_lane(polling || state==pcie_pkg::CFG_WIDTH_START),.lfsr(23'b0),
            .parity(1'b0),.after_data(1'b0),.margin(15'b0),.symbols);
        pcie_ts_watch #(.PIPE_WIDTH(W)) watch(.clk,.rst_n,.clear(clear_runs),.legacy(gen==1),.state,.os_valid(arrival[i]),
            .check_retimers(1'b0),.inverted(1'b0),.pad_link(pl),.pad_lane(pn),.os_kind,
            .ts,.keep({W/8{1'b0}}),.run(run[4*i+:4]),.ts2(ts2[i]),
            .link_pad(link_pad[i]),.lane_pad(lane_pad[i]),.last(last_ts[80*i+:80]));
        pcie_equalizer tuner(.clk,.rst_n,.active(active[i]),.gen,.state,.proposed_gen,
            .taps_ready(1'b1),.preset_gen(rx_preset_gen[3*i+:3]),.pclk_rate(timer_pclk),.tx_precode(1'b0),
            .select_deemphasis(1'b0),.test_preset(4'd4),.preset_taps(198'b0),.local_limits(12'b0),
            .ts(last_ts[80*i+:80]),.ts2(ts2[i]),.run(run[4*i+:4]),
            .tx_ts1(start_ts1),.rx_ts1(arrival[i] && os_kind==pcie_pkg::OS_TS1),
            .request_eq(1'b0),.preset_exchange(1'b0),
            .eval_done(eval_req[i]),.eval_good(1'b1),.eval_req(eval_req[i]),.accepted(accepted[i]),
            .setting_error(setting_error[i]),.restore_eq,.restart_eq,.eq,.deemph(taps));
        wire [W-1:0] word;
        pcie_lane_codec #(.PIPE_WIDTH(W),.RX(1)) sink(
            .shortened('0),.clk,.rst_n,.idle(idle[i]),.step,.gen,.seed_index(3'(i)),.skp_check(4'b0),
            .clear_parity(1'b0),.disable_scramble(1'b0),.precode(1'b0),.start_block(offset==0),
            .header(tx_header[2*i+:2]),.data_k({W/8{1'b0}}),.controls({{W/8{1'b0}},tx_data[W*i+:W]}),
            .data_in(tx_data[W*i+:W]),.data_out(word));
        logic [30:0] launched_eq;
        logic [127:0] decoded;
        always @(posedge clk) begin
            if (start_ts1) launched_eq<=eq;
            if (gen==3 && step && sent==OS_TS1) begin
                decoded[8*offset+:W]=word;
                if (finished && (listening || state==EQ0) &&
                    (decoded[7:0]!==TS1 || decoded[79:48]!=={^launched_eq,launched_eq}))
                    $fatal(1,"lane %0d changed TS1 in flight",i);
            end
            if (listening && taps!==FIR) $fatal(1,"lane %0d lost trained FIR before redo",i);
            if (state==EQ0 && start_ts1 && (eq[6:3]!==(redo && i ? 4'd4 : HINT) ||
                eq[30]!==(!redo && i) || taps!==START || {eq[29:24],eq[21:16],eq[13:8]}!==START))
                $fatal(1,"lane %0d redo=%b Phase 0 P%0d reject=%b taps %d/%d/%d",
                       i,redo,eq[6:3],eq[30],taps[5:0],taps[11:6],taps[17:12]);
        end
    end
    pcie_ltssm #(.LANES(2),.MAX_GEN(3),.PIPE_WIDTH(W)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed(3'd3),.retrain(1'b0),.link_disable(1'b0),
        .hot_reset(1'b0),.dl_active(link_up),.recovery_req(change),.received_dllp(1'b0),
        .disable_bypass(1'b1),.auto_speed_disable(1'b1),.extended_sync(1'b0),.force_eq(1'b0),
        .select_deemphasis(1'b0),.enter_compliance(1'b0),.modified_compliance(1'b0),
        .compliance_sos(1'b0),.compliance_preset(4'b0),.tx_margin(3'b0),.loop_end(2'b0),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),.clock_request(switch_clk),
        .pclk_rate(timer_pclk),.target_pclk(pclk_rate),.gen,.at_p1(power_down==2),
        .target_power,.pipe_ready(ready),.detect_done,.detected,.rx_elec_idle(2'b0),
        .rx_valid(2'b11),.os_valid(arrival),.inverted(2'b0),.ts2,.link_pad,.lane_pad,
        .disable_pair(2'b0),.os_kind({2{os_kind}}),.os_tail(8'b0),.run,.idles(4'd8),.last_ts,
        .set_start(step && offset==0),.finished,.stream_paused(stop_stream && finished),
        .packet_start(1'b0),.sent,.eq_accepted(accepted),.setting_error,
        .state,.target_gen,.proposed_gen,.detect,.tx_enable,.link_up,.in_l0,.request,.stop_stream,
        .active,.clear_runs,.restore_eq,.restart_eq,.rx_preset_gen,
        .rates,.control,.link_id,.lane_id,.pad_link,.pad_lane,.force_exit,.reset_interval);
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wait(in_l0); @(negedge clk); goal=3;
        wait(state==EQ3); wait(in_l0); @(negedge clk); goal=1;
        wait(gen==1 && in_l0); @(negedge clk); redo=1; goal=3;
        wait(listening); wait(state==EQ0);
        if (lock_sets!=9) $fatal(1,"Phase 0 after %0d/%0d sets",lock_sets,lock_sets-1);
        wait(state==EQ3); wait(in_l0);
        if (!crossed) $fatal(1,"no TS1 straddled Phase 0 entry");
        $display("PASS Gen3 x2 W%0d FIR return, 9/8 EC=01, intact TS1, P6/P4 Phase 0, Gen3 L0",W);
        $finish;
    end
    initial #200us $fatal(1,"timeout Gen%0d state=%0d run=%h",gen,state,run);
endmodule
