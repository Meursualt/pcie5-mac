// Base 5.0 §§4.2.6.2.1, 4.2.6.2.3 and 4.2.6.3.5.
// Observe the initial Gen1 link directly at the Original PIPE output.
module tb_training_response #(parameter bit ROOT=1, GAP=0);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    localparam int W=32;
    bit clk, rst_n, retrain;
    bit [2:0] target_speed=1;
    wire [3:0] rate, power_down, target_power;
    wire [2:0] gen=rate[2:0]+3'd1;
    wire [5:0] state;
    wire [2:0] target_gen;
    wire [4:0] pclk_rate, timer_pclk;
    wire [7:0] rates, control, link_id, os_kind, run, tx_k;
    wire [63:0] tx_data;
    wire [15:0] lane_id;
    wire [159:0] last_ts;
    wire [3:0] request, sent, offset;
    wire [1:0] tx_enable, os_valid, ts2, link_pad, lane_pad, disable_pair, pad_link, pad_lane;
    wire detect, link_up, in_l0, stop_stream, clear_runs, force_exit, reset_interval, finished;
    wire step, change, ready, detect_done;
    wire [1:0] idle, detected, probe, ack;
    bit [3:0] prior_rate, prior_power=2;
    pcie_pipe #(.LANES(2),.PIPE_WIDTH(W),.PCLK_MIN_KHZ(GAP ? 250000 : 62500),.HANDSHAKE_ALL_RATES(1)) pipe_ctl(
        .clk,.rst_n,.target_gen,.target_power,.detect,.tx_enable,.power_down,.rate,
        .phy_status({2{!rst_n || prior_power!=power_down || |probe || |ack}}),
        .pclk_change_ok({2{prior_rate!=rate}}),.pclk_change_ack(ack),.clock_request(change),
        .clock_switched(change),.rx_status(6'b011011),.tx_detect_rx(probe),.detected,.detect_done,
        .pclk_rate,.timer_pclk,.ready,.tx_elec_idle(idle),.tx_step(step));

    // 0: Polling.Configuration, 1: Configuration.Complete.
    // Partial Polling.Active at 24 ms, including 13 SKPs:
    // +mode=2: 1023 full TS1s -> Detect.Quiet.
    // +mode=3: 1024 full TS1s -> Polling.Configuration.
    int mode, words, complete, skps;
    bit [1:0] gap_left;
    wire timeout_case=mode>=2;
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire pad=polling || state==CFG_WIDTH_START || (ROOT && state==CFG_WIDTH_ACCEPT);
    wire prior=!ROOT && (state==CFG_LANE_WAIT || state==CFG_LANE_ACCEPT);
    wire second=prior || state==POLL_CONFIG || state==CFG_COMPLETE;
    wire measure=state==(timeout_case ? POLL_ACTIVE : mode==0 ? POLL_CONFIG : CFG_COMPLETE);
    // One 4-byte SKP per 320 words. Select the first receive phase
    // so the last 1023 or 1024 full TS1s straddle the 24 ms deadline.
    // At 250 MHz a word is transferred every fourth clock. Finish
    // the peer set in the second empty cycle before the next COM.
    wire late=timeout_case && words<24*63500-(GAP ? 4103 : 4107)-(mode==3 ? 4 : 0);
    for (genvar i=0;i<2;i++) begin : lane
        wire [79:0] ts={{4{second ? TS2_ID : TS1_ID}},8'd0,8'h02,8'd32,
                       pad ? PAD : 8'(i),polling ? PAD : 8'd0,COM};
        wire train=sent==OS_TS1 || sent==OS_TS2;
        wire phase=GAP ? gap_left==2 && offset==0 : step && offset==(i==1 ? 4 : 8);
        wire receive=measure ? !late && (i==1 || !timeout_case) && phase : finished;
        assign os_valid[i]=train && receive;
        assign os_kind[4*i+:4]=second ? OS_TS2 : OS_TS1;
        pcie_ts_watch #(.PIPE_WIDTH(W)) watch(
            .clk,.rst_n,.clear(clear_runs),.legacy(gen<3),.check_retimers(1'b0),.state,
            .os_valid(os_valid[i]),.inverted(1'b0),.pad_link(polling),.pad_lane(pad),
            .os_kind(os_kind[4*i+:4]),.ts,.keep({W/8{1'b0}}),.run(run[4*i+:4]),.ts2(ts2[i]),
            .link_pad(link_pad[i]),.lane_pad(lane_pad[i]),.disable_pair(disable_pair[i]),
            .last(last_ts[80*i+:80]));
    end
    pcie_ltssm #(.LANES(2),.PIPE_WIDTH(W),.ROOT_PORT(ROOT)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed,.retrain,.link_disable(1'b0),.hot_reset(1'b0),
        .dl_active(link_up),.recovery_req(1'b0),.received_dllp(1'b0),.disable_bypass(1'b1),
        .auto_speed_disable(1'b1),.extended_sync(1'b0),.force_eq(1'b0),.select_deemphasis(1'b0),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'd0),.tx_margin(3'd0),.loop_end(2'd0),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),.clock_request(change),.target_pclk(pclk_rate),
        .pclk_rate(timer_pclk),.gen,.at_p1(power_down==2),.pipe_ready(ready),.detect_done,
        .target_power,.detected,.rx_elec_idle(2'b00),.rx_valid(2'b11),.os_valid,.inverted(2'b00),
        .disable_pair,.ts2,.link_pad,.lane_pad,.os_tail(8'b0),.os_kind,.run,.idles(4'd8),.last_ts,
        .set_start(step && offset==0),.finished,.stop_stream,.stream_paused(stop_stream && finished),.packet_start(1'b0),
        .sent,.eq_accepted(2'b11),.setting_error(2'd0),.state,.target_gen,.detect,.tx_enable,
        .request,.rates,.lane_id,.link_up,.in_l0,.force_exit,.reset_interval,.link_id,.control,
        .pad_link,.pad_lane,.clear_runs);
    pcie_phy_tx #(.LANES(2),.PIPE_WIDTH(W)) tx(
        .clk,.rst_n,.step,.state,.gen,.idle,.request,.force_exit,.reset_interval,
        .in_stream(in_l0 || stop_stream),.stop_stream,.stream_paused(stop_stream && finished),
        .link_id,.n_fts(8'd32),.rates,.control,.pad_link,.pad_lane,.lane_id,
        .eq(62'd0),.margin(30'd0),.test_preset(8'd0),.pattern_status(16'd0),.jitter(2'd0),
        .loop_noise(2'd0),.modified(1'b0),.sos(1'b0),.seed_index(6'd8),.disable_scramble(1'b0),
        .precode(1'b0),.stream_data({2*W{1'b0}}),.stream_k({W/4{1'b0}}),
        .tx_data,.tx_k,.block_offset(offset),.finished,.sent);

    // A transferred COM begins a TS or SKP. Retire a TS only at
    // the fourth word and check the identifier on both lanes.
    bit seen, include_set;
    bit [1:0] left;
    always #(GAP ? 2 : 8) clk=!clk;
    always @(posedge clk) begin
        prior_rate<=rate;
        prior_power<=power_down;
        if (measure && step) words<=words+1;
        if (GAP) gap_left<=step ? 3 : gap_left-1'b1;
        if ((measure || (mode==1 && prior)) && |os_valid) seen<=1;
        if (measure && step) begin
            if (!left) begin
                if (tx_data[7:0]!=COM || tx_data[39:32]!=COM || !tx_k[0] || !tx_k[4])
                    $fatal(1,"bad head");
                if (&tx_k) begin
                    if (tx_data[31:8]!={3{SKP}}) $fatal(1,"bad SKP");
                    if (seen) skps<=skps+1;
                end else begin
                    include_set<=seen;
                    left<=3;
                end
            end else begin
                left<=left-1;
                if (left==1) begin
                    if (tx_data!=={8{timeout_case ? TS1_ID : TS2_ID}} || |tx_k) $fatal(1,"bad TS tail");
                    if (include_set) complete<=complete+1;
                end
            end
        end
    end
    initial begin
        if (!$value$plusargs("mode=%d",mode)) mode=0;
        repeat(4) @(negedge clk); rst_n=1;
        wait(measure); wait(!measure); @(negedge clk);
        if (left || (timeout_case && skps!=13) || complete!=(timeout_case ? (mode==2 ? 1023 : 1024) : 16) ||
            state!=(mode==0 ? CFG_WIDTH_START : mode==1 ? CFG_IDLE : mode==2 ? DET_QUIET : POLL_CONFIG))
            $fatal(1,"ROOT=%b mode=%0d state=%0d full=%0d skips=%0d words=%0d",ROOT,mode,state,complete,skps,words);
        if (!timeout_case) wait(in_l0);
        $display("PASS ROOT=%b mode=%0d state=%0d full=%0d skips=%0d words=%0d",ROOT,mode,state,complete,skps,words);
        $finish;
    end
    initial #26ms $fatal(1,"timeout %0d",state);
endmodule
