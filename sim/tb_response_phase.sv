// Recovery.RcvrCfg (Base 5.0 4.2.6.4.4): only complete transmitted
// TS2s after the peer's first qualifying TS count. MODE selects
// a speed change (0), return to Idle (1), or reconfiguration (2).
module tb_response_phase #(parameter int W=16, G=5, RX_OFFSET=4, MODE=0, LAG=2);
    timeunit 1ps;
    timeprecision 1ps;
    import pcie_pkg::*;
    bit clk, rst_n, retrain, armed;
    localparam int GOAL=MODE!=0 ? G : G==1 ? 2 : 1;
    bit [2:0] target_speed=G;
    wire [3:0] rate, power_down, target_power;
    wire [2:0] gen=rate[2:0]+3'd1;
    wire [5:0] state;
    wire [2:0] target_gen;
    wire [4:0] pclk_rate, timer_pclk;
    wire [7:0] rates, control, link_id, os_kind, run;
    wire [15:0] lane_id;
    wire [159:0] last_ts;
    wire [3:0] request, sent, offset;
    wire [1:0] tx_enable, os_valid, ts2, link_pad, lane_pad, disable_pair, pad_link, pad_lane;
    wire detect, link_up, in_l0, stop_stream, clear_runs, force_exit, reset_interval, finished;
    wire step, change, ready, detect_done;
    wire [1:0] idle, detected, probe, ack;
    bit [3:0] prior_rate, prior_power=2;
    wire measure=armed && state==RC_CONFIG && gen==G;
    pcie_pipe #(.LANES(2),.PIPE_WIDTH(W),.PCLK_MIN_KHZ(250000),.HANDSHAKE_ALL_RATES(1)) pipe_ctl(
        .clk,.rst_n,.target_gen,.target_power,.detect,.tx_enable,.power_down,.rate,
        .phy_status({2{!rst_n || prior_power!=power_down || |probe || |ack}}),
        .pclk_change_ok({2{prior_rate!=rate}}),.pclk_change_ack(ack),.clock_request(change),
        .clock_switched(change),.rx_status(6'b011011),.tx_detect_rx(probe),.detected,.detect_done,
        .pclk_rate,.timer_pclk,.ready,.tx_elec_idle(idle),.tx_step(step));
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire pad=polling || state==CFG_WIDTH_START || state==CFG_WIDTH_ACCEPT;
    wire training=sent==OS_TS1 || sent==OS_TS2;
    wire second=measure ? MODE!=2 : sent==OS_TS2;
    wire [1:0] ec=state==EQ1 ? 1 : state==EQ2 || state==EQ3 ? 3 : 0;
    localparam int DIV=G==1 ? W/8 : W==32 ? 2 : 1;
    int arrivals[2], responses[2], exits, gaps, skips, delay_count;
    bit [1:0] seen, counting;
    // Independent receive phase, with lane 1 one PCLK behind lane 0.
    bit [3:0] phase;
    wire arrival=measure && step && phase==RX_OFFSET;
    // Delay Gen1 receiver lock so that a SKP falls within the response.
    bit wait_lock;
    bit delayed;
    always #(rst_n ? 8000>>timer_pclk : 2000) clk=!clk;
    always @(posedge clk) begin
        prior_rate<=rate;
        prior_power<=power_down;
        if (measure && step) phase<=phase+W/8;
        delayed<=arrival;
        if (measure) begin
            if (G<3) begin
                if (step!=(delay_count==DIV-1)) $fatal(1,"TxDataValid interval");
                delay_count<=step ? 0 : delay_count+1;
            end
            if (step && offset==0) counting<=seen;
            if (seen[1] && !step) gaps<=gaps+1;
            if (seen[1] && finished && sent==OS_EIEOS) exits<=exits+1;
            if (seen[1] && finished && sent==OS_SKP) skips<=skips+1;
        end
    end
    for (genvar i=0;i<2;i++) begin : lane
        // For same-rate Recovery, lane 1 leads and both lanes qualify.
        // With a speed change only lane 1 qualifies.
        // LAG=36 delays the other lane past the first Gen5 EIEOS pair.
        wire good=MODE!=0 ? i==1 || arrivals[i]>=LAG :
                  G==2 ? i==1 || arrivals[i]==2 : i==0 ? arrivals[i]==0 : arrivals[i]>=2;
        wire peer_exit=G>1 && arrivals[i]%(G==5 ? 34 : 33)>=32;
        wire [7:0] field={rates[7],1'b0,rate_mask(G==1 ? 3'd2 : 3'(G)),1'b0};
        wire [31:0] info=gen<3 ? {4{second ? TS2_ID : TS1_ID}} :
                         second ? 32'h45454500 : {^ec,29'd0,ec};
        wire [7:0] number=measure && MODE==2 ? PAD : 8'(i);
        wire [79:0] ts={info,8'd0,field,8'd32,number,8'd0,gen<3 ? COM : second ? TS2 : TS1};
        assign os_valid[i]=measure ? (i==0 ? arrival : delayed) : state==RC_WAIT || (!wait_lock && training && finished);
        assign os_kind[4*i+:4]=state==RC_WAIT ? OS_EIOS : !measure ? sent :
                             peer_exit ? OS_EIEOS : !good ? OS_BAD : second ? OS_TS2 : OS_TS1;
        always @(posedge clk) if (measure) begin
            if (os_valid[i]) begin
                arrivals[i]<=arrivals[i]+1;
                if (os_kind[4*i+:4]==(MODE==2 ? OS_TS1 : OS_TS2)) seen[i]<=1;
            end
            if ((MODE==1 || (MODE==0 && G==2)) && finished && sent==OS_EIEOS) responses[i]<=0;
            else if (counting[i] && finished && sent==OS_TS2) responses[i]<=responses[i]+1;
        end
        pcie_ts_watch #(.PIPE_WIDTH(W)) watch(
            .clk,.rst_n,.clear(clear_runs),.legacy(gen<3),.check_retimers(1'b0),.state,
            .os_valid(os_valid[i]),.inverted(1'b0),.pad_link(polling),.pad_lane(pad || number==PAD),
            .os_kind(os_kind[4*i+:4]),.ts,.keep({W/8{1'b0}}),.run(run[4*i+:4]),.ts2(ts2[i]),
            .link_pad(link_pad[i]),.lane_pad(lane_pad[i]),.disable_pair(disable_pair[i]),
            .last(last_ts[80*i+:80]));
    end
    pcie_ltssm #(.LANES(2),.PIPE_WIDTH(W),.ROOT_PORT(1)) dut(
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
        .block_offset(offset),.finished,.sent);

    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wait(in_l0 && gen==G); @(negedge clk);
        armed=1; target_speed=GOAL; retrain=1; @(negedge clk); retrain=0;
        if (G==1 && MODE==0) begin
            wait(state==RC_LOCK); wait_lock=1;
            do @(posedge clk); while (!(finished && sent==OS_SKP));
            repeat(50) do @(posedge clk); while (!(finished && sent==OS_TS1));
            @(negedge clk); wait_lock=0;
        end
        wait(measure); wait(!measure); @(negedge clk); armed=0;
        if (MODE!=0) begin
            if (state!=(MODE==1 ? RC_IDLE : CFG_WIDTH_START) || responses[1]<16 || responses[0]>=responses[1] ||
                (MODE==1 && G==5 && LAG==36 && exits!=2))
                $fatal(1,"mode %0d state %0d, complete TS2s %0d/%0d",MODE,state,responses[0],responses[1]);
        end else if (state!=RC_EIOS || responses[1]<(G<3 ? 32 : 128) ||
            (G==1 ? !skips : !exits) || (G!=2 && responses[0]<=responses[1]) ||
            (G>=3 && !gaps))
            $fatal(1,"Gen%0d x2 W%0d RX offset %0d TS2s=%0d/%0d EIEOS=%0d SKP=%0d gaps=%0d",
                   G,W,RX_OFFSET,responses[0],responses[1],exits,skips,gaps);
        wait(in_l0 && gen==GOAL);
        $display("PASS Gen%0d x2 W%0d RX offset %0d TS2s=%0d/%0d EIEOS=%0d SKP=%0d gaps=%0d, Gen%0d L0",
                 G,W,RX_OFFSET,responses[0],responses[1],exits,skips,gaps,GOAL);
        $finish;
    end
    initial begin
        repeat(50000) @(posedge clk);
        $fatal(1,"stalled at state %0d Gen%0d run %h",state,gen,run);
    end
endmodule
