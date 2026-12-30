// Base 5.0 4.2.4.3: TS2s from Lanenum.Accept can already qualify
// the EP, but the EIEOS timer resets on a TS2 received in Complete.
module tb_eieos_phase #(parameter int G=3, W=32, parameter bit CROSS_SKIP=0);
    timeunit 1ps;
    timeprecision 1ps;
    import pcie_pkg::*;
    bit clk, rst_n, recover, resize;
    bit [2:0] speed=1;
    wire [3:0] rate, power_down, target_power;
    wire [2:0] gen=rate[2:0]+3'd1;
    wire [5:0] state;
    wire [2:0] target_gen;
    wire [4:0] pclk_rate, timer_pclk;
    wire [7:0] rates, control, link_id, run;
    logic [7:0] os_kind;
    logic [1:0] os_valid;
    wire [3:0] tx_header;
    wire [2*W-1:0] tx_data;
    wire [15:0] lane_id;
    wire [159:0] last_ts;
    wire [3:0] request, sent, offset;
    wire [1:0] tx_enable, ts2, link_pad, lane_pad, disable_pair, pad_link, pad_lane;
    wire detect, link_up, in_l0, stop_stream, clear_runs, force_exit, reset_interval, finished;
    wire step, change, ready, detect_done;
    wire [1:0] idle, detected, probe, ack;
    bit [3:0] prior_rate, prior_power=2;
    pcie_pipe #(.LANES(2),.PIPE_WIDTH(W),.PCLK_MIN_KHZ(250000),.PCLK_GEN3_KHZ(16000000/W),.HANDSHAKE_ALL_RATES(1)) pipe_ctl(
        .clk,.rst_n,.target_gen,.target_power,.detect,.tx_enable,.power_down,.rate,
        .phy_status({2{!rst_n || prior_power!=power_down || |probe || |ack}}),
        .pclk_change_ok({2{prior_rate!=rate}}),.pclk_change_ack(ack),.clock_request(change),
        .clock_switched(change),.rx_status(6'b011011),.tx_detect_rx(probe),.detected,.detect_done,
        .pclk_rate,.timer_pclk,.ready,.tx_elec_idle(idle),.tx_step(step));

    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire reassign=resize && state==RC_CONFIG;
    wire pad=polling || state==CFG_WIDTH_START || reassign;
    wire measure=state==CFG_COMPLETE && gen==G;
    wire train=sent==OS_TS1 || sent==OS_TS2;
    wire second=state==CFG_LANE_WAIT || state==CFG_LANE_ACCEPT || state==CFG_COMPLETE ||
                state==POLL_CONFIG || (state==RC_CONFIG && !reassign);
    wire upgrade=speed>gen && (state==RC_LOCK || state==RC_CONFIG);
    wire [7:0] rate_field={upgrade,1'b0,rate_mask(speed),1'b0};
    wire [1:0] ec=state==EQ0 ? 1 : state==EQ1 || state==EQ2 ? 2 : 0;
    wire [31:0] info=gen<3 ? {{3{second ? TS2_ID : TS1_ID}},upgrade && second ? 8'ha0 : second ? TS2_ID : TS1_ID} :
                       second ? {16'h4545,upgrade ? 8'ha0 : TS2_ID,8'd0} : {^ec,29'd0,ec};
    int arrivals, sent_sets, first_at, exits, gaps, blocks, skips;
    bit seen;
    wire peer_exit=arrivals==32 || (G==5 && arrivals==33);
    for (genvar i=0;i<2;i++) begin : lane
        logic [79:0] ts;
        logic pl, pn;
        // Corrupt four TS2s on lane 0; delay lane 1 beyond one EIEOSQ.
        wire damaged=arrivals<(i==0 ? 4 : 44);
        // The parser registers its result. The TS2 ending on the
        // Lanenum.Accept exit edge becomes visible in Complete.
        always @(posedge clk) begin
            os_valid[i]<=rst_n && (state==RC_WAIT || (finished && (train || measure)));
            os_kind[4*i+:4]<=state==RC_WAIT ? OS_EIOS : measure && peer_exit ? OS_EIEOS :
                             measure && damaged ? OS_BAD : second ? OS_TS2 : OS_TS1;
            ts<={info,8'd0,rate_field,8'd32,pad ? PAD : 8'(i),polling ? PAD : 8'd0,
                 gen<3 ? COM : second ? TS2 : TS1};
            pl<=polling;
            pn<=pad;
        end
        pcie_ts_watch #(.PIPE_WIDTH(W)) watch(
            .clk,.rst_n,.clear(clear_runs),.legacy(gen<3),.check_retimers(1'b0),.state,
            .os_valid(os_valid[i]),.inverted(1'b0),.pad_link(pl),.pad_lane(pn),
            .os_kind(os_kind[4*i+:4]),.ts,.keep({W/8{1'b0}}),.run(run[4*i+:4]),.ts2(ts2[i]),
            .link_pad(link_pad[i]),.lane_pad(lane_pad[i]),.disable_pair(disable_pair[i]),
            .last(last_ts[80*i+:80]));
    end
    pcie_ltssm #(.LANES(2),.PIPE_WIDTH(W),.ROOT_PORT(0)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed(3'(G)),.retrain(1'b0),.link_disable(1'b0),.hot_reset(1'b0),
        .dl_active(link_up),.recovery_req(recover),.received_dllp(1'b0),.disable_bypass(1'b1),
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
        .tx_data,.tx_header,.block_offset(offset),.finished,.sent);

    always #(rst_n ? 8000>>timer_pclk : 2000) clk=!clk;
    wire [127:0] pattern=exit_pattern(3'(G));
    bit in_complete;
    always @(posedge clk) begin
        prior_rate<=rate;
        prior_power<=power_down;
        if (&idle) blocks<=0;
        else if (step && offset==0) blocks<=blocks+1;
        in_complete<=measure;
        if (measure) begin
            if (finished) arrivals<=arrivals+1;
            if (in_complete && os_valid[0] && os_kind[3:0]==OS_TS2 && !seen) begin
                seen<=1;
                first_at<=sent_sets;
            end
            if (!step) gaps<=gaps+1;
            if (G==5 && exits==1 && step && sent!=OS_EIEOS)
                $fatal(1,"interrupted EIEOSQ");
            if (seen && !exits && finished && sent==OS_SKP) skips<=skips+1;
            if (step && offset==0 && tx_header=={2{HDR_OS}} && tx_data[7:0]==TS2)
                sent_sets<=sent_sets+1;
            if (step && sent==OS_EIEOS) begin
                if (tx_data!=={2{pattern[8*offset+:W]}}) $fatal(1,"bad EIEOS");
                if (offset==0) begin
                    if (!seen || sent_sets-first_at!=32)
                        $fatal(1,"Gen%0d first TS2 at %0d, EIEOS after %0d further TS2s",G,first_at,sent_sets-first_at);
                    exits<=exits+1;
                end
            end
        end
    end
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wait(in_l0);
        for (int n=3;n<=G;n++) begin
            @(negedge clk); speed=n; recover=1; @(negedge clk); recover=0;
            wait(in_l0 && gen==n);
        end
        // Put the next scheduled SKP inside the 32-set interval.
        if (CROSS_SKIP) wait(blocks==310);
        @(negedge clk); resize=1; recover=1; @(negedge clk); recover=0;
        wait(state==CFG_WIDTH_START); @(negedge clk); resize=0;
        wait(measure); wait(in_l0);
        if (first_at!=5 || exits!=(G==5 ? 2 : 1) || !gaps || gen!=G || (CROSS_SKIP && skips!=1))
            $fatal(1,"incomplete exchange, SKP=%0d",skips);
        $display("PASS Gen%0d x2 W%0d first TS2 at %0d, +32 TS2s (%0d SKP), %0d EIEOS, %0d gaps, L0",
                 G,W,first_at,skips,exits,gaps);
        $finish;
    end
    initial begin
        repeat(75000) @(posedge clk);
        $fatal(1,"timeout state=%0d gen=%0d run=%h",state,gen,run);
    end
endmodule
