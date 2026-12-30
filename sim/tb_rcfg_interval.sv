// Base 5.0 4.2.4.3. A peer starts TS2 as the local TS count reaches 32.
// The first TS2 received in RcvrCfg starts a fresh EIEOS interval.
module tb_rcfg_interval #(parameter int G=3, W=32, parameter bit ROOT=0, EARLY=0);
    timeunit 1ps;
    timeprecision 1ps;
    import pcie_pkg::*;
    localparam int B=W/8, EIEOS_PER_SEQ=G==5 ? 2 : 1;
    bit clk, rst_n, recover, probe_phase;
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
    wire [2*B-1:0] tx_k;
    wire [2*W-1:0] tx_data;
    wire [15:0] lane_id;
    wire [159:0] last_ts;
    wire [3:0] request, sent, offset;
    wire [1:0] tx_enable, ts2, link_pad, lane_pad, disable_pair, pad_link, pad_lane;
    wire detect, link_up, in_l0, stop_stream, clear_runs, force_exit, reset_interval, finished;
    wire step, change, ready, detect_done;
    wire [1:0] idle, detected, probe, ack;
    bit [3:0] prior_rate, prior_power=2;
    pcie_pipe #(.LANES(2),.PIPE_WIDTH(W),.PCLK_MIN_KHZ(250000),.HANDSHAKE_ALL_RATES(1)) pipe_ctl(
        .clk,.rst_n,.target_gen,.target_power,.detect,.tx_enable,.power_down,.rate,
        .phy_status({2{!rst_n || prior_power!=power_down || |probe || |ack}}),
        .pclk_change_ok({2{prior_rate!=rate}}),.pclk_change_ack(ack),.clock_request(change),
        .clock_switched(change),.rx_status(6'b011011),.tx_detect_rx(probe),.detected,.detect_done,
        .pclk_rate,.timer_pclk,.ready,.tx_elec_idle(idle),.tx_step(step));

    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;

    int sets, after_rx, exits, blocks, last_exit;
    bit seen;
    wire train=sent==OS_TS1 || sent==OS_TS2;
    wire measure=probe_phase && (state==RC_LOCK || state==RC_CONFIG);
    wire pad=polling || state==CFG_WIDTH_START || (ROOT && state==CFG_WIDTH_ACCEPT);
    wire second=(!ROOT && (state==CFG_LANE_WAIT || state==CFG_LANE_ACCEPT)) || state==CFG_COMPLETE ||
                state==POLL_CONFIG || (state==RC_CONFIG && (!measure || sets>=31));
    wire upgrade=(speed>gen || probe_phase) && (state==RC_LOCK || state==RC_CONFIG);
    wire [7:0] rate_field={upgrade,1'b0,rate_mask(ROOT ? G : speed),1'b0};
    wire [1:0] ec=ROOT ? (state==EQ1 ? 1 : state==EQ2 || state==EQ3 ? 3 : 0) :
                         (state==EQ0 ? 1 : state==EQ1 || state==EQ2 ? 2 : 0);
    wire [31:0] info=gen<3 ? {{3{second ? TS2_ID : TS1_ID}},speed>=3 && speed>gen && second ? 8'ha0 : second ? TS2_ID : TS1_ID} :
                     second ? {16'h4545,speed>gen ? 8'ha0 : TS2_ID,8'd0} : {^ec,29'd0,ec};
    // EARLY puts the registered first TS2 on the local set's last beat.
    // At 5 GT/s x 32 the 250 MHz PCLK inserts a gap between words.
    wire before_last=G==2 && W==32 ? !step && offset==16-B : step && offset==16-2*B;
    wire peer_end=EARLY && measure ? before_last : finished;
    // Model the one-cycle registered OS decoder on both configured lanes.
    for (genvar i=0;i<2;i++) begin : lane
        logic [79:0] ts;
        logic pl, pn;
        always @(posedge clk) begin
            os_valid[i]<=rst_n && (state==RC_WAIT || (peer_end && train));
            os_kind[4*i+:4]<=state==RC_WAIT ? OS_EIOS : second ? OS_TS2 : OS_TS1;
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
    pcie_ltssm #(.LANES(2),.PIPE_WIDTH(W),.ROOT_PORT(ROOT)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed(speed),.retrain(ROOT && recover),.link_disable(1'b0),.hot_reset(1'b0),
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
        .tx_data,.tx_header,.tx_k,.block_offset(offset),.finished,.sent);

    always #(rst_n ? 8000>>timer_pclk : 2000) clk=!clk;

    logic [127:0] symbols;
    logic [15:0] codes;
    bit count_set;
    always @(posedge clk) begin
        prior_rate<=rate; prior_power<=power_down;
        if (&idle) blocks=0;
        else if (step && offset==0) blocks++;
        if (measure) begin
            if (finished && train) sets<=sets+1;
            if (!seen && state==RC_CONFIG && os_valid[0] && os_kind[3:0]==OS_TS2) begin
                if (sets+finished!=32 || finished!==EARLY)
                    $fatal(1,"first TS2 at %0d local sets, last beat=%b",sets,finished);
                seen=1;
            end
            // Only sets that start after reception count toward the new interval.
            if (step && offset==0) count_set=seen;
            if (count_set && step && G==2) begin
                symbols[8*offset+:W]=tx_data[W-1:0];
                codes[offset+:B]=tx_k[B-1:0];
                if (offset==16-B) begin
                    if (symbols[7:0]!=COM || !codes[0]) $fatal(1,"missing COM");
                    if (codes==16'h7fff && symbols[119:8]=={14{EIE}} && symbols[127:120]==TS1_ID) begin
                        if (after_rx-last_exit!=32) $fatal(1,"Gen2 EIEOS after %0d TS2",after_rx-last_exit);
                        last_exit=after_rx;
                    end else if (codes==1 && symbols[127:120]==TS2_ID && symbols[39]) after_rx++;
                    else $fatal(1,"Gen2 unexpected OS %h K=%h",symbols,codes);
                end
            end
            if (seen && step && offset==0 && G>=3) begin
                if (tx_header[1:0]!==HDR_OS) $fatal(1,"training header");
                if (G==5 && exits[0] && tx_data[7:0]!==EIEOS) $fatal(1,"interrupted EIEOSQ");
                if (tx_data[7:0]==TS2) after_rx++;
                if (tx_data[7:0]==EIEOS) begin
                    if (after_rx!=32*(1+exits/EIEOS_PER_SEQ))
                        $fatal(1,"Gen%0d early EIEOS after %0d TS2, exits=%0d",G,after_rx,exits);
                    exits++;
                end
            end
        end
    end
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wait(in_l0);
        for (int n=G==2 ? 2 : 3;n<=G;n++) begin
            @(negedge clk); speed=n; recover=1; @(negedge clk); recover=0;
            wait(in_l0 && gen==n);
        end
        wait(blocks%16==2);
        @(negedge clk); probe_phase=1; recover=1; @(negedge clk); recover=0;
        wait(state==RC_EIOS);
        do @(posedge clk); while (!step);
        if (G>=3 && {tx_header[1:0],tx_data[7:0]}!=={HDR_OS,EIOS}) $fatal(1,"expected EIOS");
        @(negedge clk); probe_phase=0;
        wait(in_l0);
        // Recovery.Speed starts with EIOS if the last TS2 ends an interval.
        if (gen!=G || (G==2 ? after_rx-last_exit!=32 :
                      after_rx<128 || (EARLY && after_rx!=128) || exits!=(after_rx-1)/32*EIEOS_PER_SEQ))
            $fatal(1,"Gen%0d TS2=%0d EIEOS=%0d",gen,after_rx,exits);
        $display("PASS Gen%0d ROOT=%b W%0d EARLY=%b after first peer TS2: %0d TS2 %0d EIEOS, L0",G,ROOT,W,EARLY,after_rx,G==2 ? last_exit/32 : exits);
        $finish;
    end
    initial begin
        repeat(75000) @(posedge clk);
        $fatal(1,"timeout state=%0d gen=%0d sets=%0d run=%h",state,gen,sets,run);
    end
endmodule
