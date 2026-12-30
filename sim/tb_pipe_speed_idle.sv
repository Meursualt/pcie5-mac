// Base 5.0 section 4.2.6.4.3. Measure from the actual PIPE idle edge.
// The partner has already entered idle when the last EIOS completes.
module tb_pipe_speed_idle #(
    parameter int W=8, F1=4000000, F2=4000000, F3=0, HOLD_NS=0,
    parameter bit ALL_RATES=0, EXPECT_TIMEOUT=0, RX_RESTART=0,
    // Extra old clocks, new clocks before confirmation and clocks
    // beyond the first PhyStatus opportunity after PclkChangeAck.
    parameter int CLK_WAIT=0, CLK_ACK_DELAY=0, STATUS_DELAY=0, RETURN_NS=HOLD_NS, PERIOD_PPM=0
);
    timeunit 1ps;
    timeprecision 1fs;
    import pcie_pkg::*;
    localparam int B=W/8;
    localparam int G=F3 ? 3 : 2, FAST=F3 ? F3 : F2;
    localparam bit HANDSHAKE=ALL_RATES || F1!=FAST;
    bit peer_idle, clk, rst_n, retrain, pclk_change_ok, clock_switched;
    wire clock_request, pclk_change_ack, rx_standby;
    wire [3:0] target_power, power_down, rate, request;
    // Scale physical PCLK only. The requested PIPE codes stay nominal.
    function automatic int half_period_fs(input int khz);
        return int'(64'(500000000/khz) * 64'(1000000+PERIOD_PPM) / 1000);
    endfunction
    int half_fs=half_period_fs(F1);
    int switch_cycles, status_cycles;
    always begin
        #(half_fs*1fs) clk=1; #(half_fs*1fs) clk=0;
        // Wait on the old clock, then run the new clock before confirming.
        clock_switched=clock_request && switch_cycles>=CLK_WAIT+CLK_ACK_DELAY;
        if (clock_request && switch_cycles>=CLK_WAIT) half_fs=half_period_fs(rate==0 ? F1 : FAST);
        switch_cycles=clock_request ? switch_cycles+1 : 0;
    end
    wire [5:0] state;
    wire [2:0] target_gen;
    wire [2:0] gen=rate[2:0]+1'b1;
    wire [4:0] timer_pclk, target_pclk;
    wire tx_enable, tx_detect_rx, tx_data_valid, tx_elec_idle, tx_step, tx_start_block;
    wire pipe_ready, detect, detect_done, detected, link_up, in_l0, stop_stream;
    bit [3:0] old_power=2, old_rate;
    int wait_cycles;
    wire [31:0] hold_ns=rate==0 ? RETURN_NS : HOLD_NS;
    wire rate_ack=HANDSHAKE ? pclk_change_ok && pclk_change_ack && status_cycles==STATUS_DELAY : rate!=old_rate;
    always @(posedge clk) begin
        old_power<=power_down;
        old_rate<=rate;
        if (rate!=old_rate && HANDSHAKE) begin
            wait_cycles<=int'((hold_ns*64'd500000+half_fs-1)/half_fs);
            pclk_change_ok<=hold_ns==0;
        end else if (wait_cycles!=0) begin
            wait_cycles<=wait_cycles-1;
            pclk_change_ok<=wait_cycles==1;
        end else if (rate_ack) pclk_change_ok<=0;
        status_cycles<=pclk_change_ack ? status_cycles+1 : 0;
    end

    pcie_pipe #(.LANES(1),.PIPE_WIDTH(W),.PCLK_GEN1_KHZ(F1),.PCLK_GEN2_KHZ(F3 ? 0 : F2),.PCLK_GEN3_KHZ(F3),
        .HANDSHAKE_ALL_RATES(ALL_RATES)) pipe_ctl(
        .clk,.rst_n,.target_gen,.target_power,.detect,.tx_enable,.tx_detect_rx,
        .phy_status(tx_detect_rx || power_down!=old_power || rate_ack),
        .rx_status(3'b011),.pclk_change_ok,.pclk_change_ack,.clock_request,.clock_switched,
        .rx_standby,.tx_start_block,.ready(pipe_ready),
        .detect_done,.detected,.rate,.power_down,.pclk_rate(target_pclk),.timer_pclk,.tx_elec_idle,.tx_data_valid,.tx_step);

    bit [3:0] offset;
    wire finished=tx_step && ((gen<3 && request==OS_DATA) || offset==(gen<3 && request==OS_EIOS ? 4-B : 16-B));
    always @(posedge clk)
        if (tx_elec_idle || finished) offset<=0;
        else if (tx_step) offset<=offset+4'(B);
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire ts2=state==POLL_CONFIG || state==CFG_COMPLETE || state==RC_CONFIG;
    wire abort_speed=state==RC_CONFIG && gen==G;
    wire eios=abort_speed || (state==RC_EIOS && finished);
    wire train=!eios && finished && (request==OS_TS1 || request==OS_TS2);
    wire [7:0] rates;
    wire [1:0] ec=state==EQ1 ? 1 : state==EQ2 || state==EQ3 ? 3 : 0;
    wire [79:0] ts={30'b0,ec,8'd0,rates[7],1'b0,rate_mask(G[2:0]),1'b0,32'd0};
    pcie_ltssm #(.LANES(1),.PIPE_WIDTH(W),.MAX_GEN(G),.ROOT_PORT(1)) training(
        .clk,.rst_n,.enable(1'b1),.target_speed(G[2:0]),.retrain,.link_disable(1'b0),.hot_reset(1'b0),
        .dl_active(link_up),.recovery_req(1'b0),.received_dllp(1'b0),.disable_bypass(1'b1),
        .auto_speed_disable(1'b1),.extended_sync(1'b0),.force_eq(1'b0),.select_deemphasis(1'b0),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'd0),.tx_margin(3'd0),.loop_end(1'b0),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),.pclk_rate(timer_pclk),.clock_request,.target_pclk,.gen,
        .pipe_ready,.at_p1(power_down==2),.detect_done,.detected,.rx_elec_idle(peer_idle),.rx_valid(!peer_idle),
        .os_valid(train || eios),.inverted(1'b0),.ts2,.link_pad(polling),
        .lane_pad(polling || state==CFG_WIDTH_START || state==CFG_WIDTH_ACCEPT),.disable_pair(1'b0),
        .os_kind(eios ? pcie_pkg::OS_EIOS : ts2 ? pcie_pkg::OS_TS2 : pcie_pkg::OS_TS1),
        .os_tail(4'b0),.run(train ? 4'd8 : 4'd0),.idles(4'd8),.last_ts(ts),.set_start(tx_step && offset==0),.finished,
        .stream_paused(stop_stream && tx_step),.packet_start(1'b0),.sent(request),
        .eq_accepted(1'b1),.setting_error(1'b0),.state,.target_gen,.target_power,.detect,
        .tx_enable,.link_up,.in_l0,.request,.rates,.stop_stream);

    time start, changed, duration;
    bit idle=1, failed;
    int exits;
    always @(posedge clk) if (rst_n && rate!=old_rate) begin
        if (!idle || !tx_elec_idle || !rx_standby || pipe_ready || $time<=start)
            $fatal(1,"rate change outside idle");
        changed=$time;
    end
    always @(posedge clk) if (rst_n && tx_elec_idle!=idle) begin
        if (!tx_data_valid) $fatal(1,"unqualified TxElecIdle");
        idle=tx_elec_idle;
        if (link_up && idle) start=$time;
        if (link_up && !idle) begin
            duration=$time-start;
            $display("Gen%0d Rate at +%0d ps, PIPE idle %0d ps",gen,changed-start,duration);
            if (changed<=start || !pipe_ready || !tx_step || tx_start_block!==(gen>=3) ||
                (62500<<timer_pclk)!=(gen==1 ? F1 : FAST) ||
                gen!=(exits==0 ? G : 1) || duration<(exits==0 ? 800000 : 6000000) ||
                duration>1000000000) failed=1;
            exits++;
        end
    end
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wait(in_l0); @(negedge clk); retrain=1; @(negedge clk); retrain=0;
        wait(exits==2 || (exits==1 && state==DET_QUIET));
        if (failed || EXPECT_TIMEOUT!=(exits==1)) $fatal(1,"Recovery.Speed idle interval");
        if (EXPECT_TIMEOUT) begin
            duration=$time-start;
            if (!tx_elec_idle || gen!=1 || changed<=start || duration<6000000 ||
                duration>1000000000) $fatal(1,"incorrect late response at %0d ps",duration);
            while (!pipe_ready) begin
                @(posedge clk);
                if (!tx_elec_idle) $fatal(1,"resumed TX during expired handover");
            end
            if (RX_RESTART) begin
                // A late switch loses the link. The partner has already
                // resumed signaling at Gen1 when PIPE completes the return.
                repeat (24) begin
                    @(negedge clk);
                    if (state!=DET_QUIET || power_down!=0 || !tx_elec_idle || tx_detect_rx)
                        $fatal(1,"P1 or Detect before partner quiet: state=%0d power=%0d",state,power_down);
                end
                peer_idle=1;
                wait(power_down==2);
                @(negedge clk); peer_idle=0;
                wait(tx_detect_rx);
                if (power_down!=2 || !tx_elec_idle) $fatal(1,"invalid P1 receiver detection");
                wait(state==POLL_ACTIVE && tx_step);
                $display("PASS Recovery.Speed timeout to P1 after partner quiet and new Polling TS1");
            end
            $display("PASS PIPE late return to Detect at +%0d ps, TX still idle",duration);
        end else $display("PASS PIPE idle after negotiated speed and aborted return");
        $finish;
    end
    initial #3ms $fatal(1,"timeout state %0d Gen%0d",state,gen);
endmodule
