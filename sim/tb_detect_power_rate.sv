// PIPE 5.1 8.3, 8.6.1, 8.9. Stop the Gen2 port between the two
// P1 acknowledgements, then return to Gen1 without waking through P0.
module tb_detect_power_rate #(parameter bit FIXED=0, ALL_RATES=0);
    timeunit 1ps;
    timeprecision 1ps;
    import pcie_pkg::*;
    localparam int F1=FIXED ? 250000 : 62500, F2=FIXED ? 250000 : 125000;
    localparam bit HANDSHAKE=!FIXED || ALL_RATES;
    bit clk, rst_n, enable=1, enter_sleep, clock_switched;
    bit [1:0] phy_status, pclk_change_ok, beat;
    bit [5:0] rx_status;
    wire [5:0] state;
    wire [3:0] power_down, target_power, rate, request;
    wire [2:0] target_gen;
    wire [2:0] gen=rate[2:0]+1'b1;
    wire [4:0] pclk_rate, timer_pclk;
    wire [1:0] tx_enable, tx_detect_rx, tx_elec_idle, rx_standby, detected, pclk_change_ack;
    wire [7:0] rates;
    wire [15:0] lane_id;
    wire detect, detect_done, ready, tx_step, clock_request, in_l0, link_up, stop_stream;
    int half_ps=500000000/F1;
    always begin
        #(half_ps) clk=1;
        if (clock_switched) half_ps=8000>>pclk_rate;
        #(half_ps) clk=0;
    end
    pcie_pipe #(.LANES(2),.PIPE_WIDTH(32),.PCLK_GEN1_KHZ(F1),.PCLK_GEN2_KHZ(F2),
        .HANDSHAKE_ALL_RATES(ALL_RATES)) pipe_ctl(
        .clk,.rst_n,.target_gen,.target_power,.detect,.tx_enable,.phy_status,.rx_status,
        .pclk_change_ok,.clock_switched,.clock_request,.pclk_change_ack,.ready,.detect_done,
        .detected,.rate,.power_down,.pclk_rate,.timer_pclk,.tx_detect_rx,.tx_elec_idle,.rx_standby,.tx_step);

    // Supply the peer's qualified TS fields and an EIOS before each idle.
    wire finished=tx_step && (beat==3 || request==OS_DATA || request==OS_EIOS);
    always @(posedge clk)
        if (!rst_n || finished) beat<=0;
        else if (tx_step) beat<=beat+1'b1;
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire pad=polling || state==CFG_WIDTH_START || state==CFG_WIDTH_ACCEPT;
    wire ts2=request==OS_TS2;
    wire train=tx_step && (request==OS_TS1 || ts2);
    wire eios=finished && request==OS_EIOS;
    wire idle=state==RC_WAIT || state==RC_SPEED || state==L1_ENTRY || state==L1_IDLE;
    wire [159:0] last_ts;
    for (genvar i=0;i<2;i++)
        assign last_ts[80*i+:80]={40'd0,rates[7],7'h06,8'd32,lane_id[8*i+:8],8'd0,COM};
    pcie_ltssm #(.LANES(2),.ROOT_PORT(1),.MAX_GEN(2)) training(
        .clk,.rst_n,.enable,.target_speed(3'd2),.retrain(1'b0),.link_disable(1'b0),.hot_reset(1'b0),
        .dl_active(link_up),.recovery_req(1'b0),.received_dllp(1'b0),.disable_bypass(1'b1),
        .auto_speed_disable(1'b1),.extended_sync(1'b0),.force_eq(1'b0),.select_deemphasis(1'b0),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'd0),.tx_margin(3'd0),.loop_end(2'b0),.pm_rx_pending(1'b0),.framing_error(1'b0),
            .enter_sleep,.enter_l2(1'b0),
        .wake_link(1'b0),.clock_request,.target_pclk(pclk_rate),.pclk_rate(timer_pclk),.gen,
        .at_p1(power_down==2),.pipe_ready(ready),.detect_done,.detected,
        .rx_elec_idle({2{idle}}),.rx_valid({2{!idle}}),.os_valid({2{train || eios}}),
        .inverted(2'b0),.disable_pair(2'b0),.ts2({2{ts2}}),.link_pad({2{polling}}),.lane_pad({2{pad}}),
        .os_kind({2{request}}),.os_tail(8'b0),.run(train ? 8'h88 : 8'h00),.idles(4'd8),.last_ts,
        .set_start(tx_step && beat==0),.finished,.stop_stream,.stream_paused(stop_stream && tx_step),
        .packet_start(1'b0),.sent(request),.eq_accepted(2'b11),.setting_error(2'd0),
        .state,.target_gen,.target_power,.detect,.tx_enable,.request,.rates,.lane_id,.link_up,.in_l0);

    task automatic pulse(input bit [1:0] lane);
        phy_status=lane;
        @(negedge clk);
        phy_status=0;
    endtask
    // A present result lasts exactly one PCLK on its own physical lane.
    // RxStatus is zero for all power and rate acknowledgements.
    task automatic probe(input bit [1:0] present);
        time first_done;
        for (int pass=0;pass<(present==3 ? 1 : 2);pass++) begin
            do @(negedge clk); while (!tx_detect_rx);
            if (tx_detect_rx!=3 || power_down!=2 || rate!=0 || ready) $fatal(1,"invalid probe");
            if (pass && (state!=DET_REPEAT || $time-first_done<12ms)) $fatal(1,"early repeat");
            rx_status=present[1] ? 6'b011_000 : 0; pulse(2); rx_status=0;
            repeat(3) @(negedge clk);
            if (tx_detect_rx!=3 || detect_done || ready || detected[1]!==present[1])
                $fatal(1,"lost lane 1 result");
            rx_status=present[0] ? 6'b000_011 : 0; pulse(1); rx_status=0;
            if (!detect_done || detected!==present || tx_detect_rx || power_down!=2)
                $fatal(1,"probe result");
            first_done=$time;
        end
        do @(negedge clk); while (power_down==2);
        if (power_down!=0 || state!=POLL_ACTIVE || detect_done) $fatal(1,"P0 after probe");
        pulse(1);
        if (ready || tx_step || tx_elec_idle!=3) $fatal(1,"early P0");
        pulse(2);
        if (!ready || !tx_step || request!=OS_TS1 || tx_elec_idle!==~present) $fatal(1,"Polling TS1");
    endtask

    task automatic change_rate(input bit up);
        do @(negedge clk); while (rate!=up);
        if (power_down!=(up ? 0 : 2) || rx_standby!={2{up}} || ready ||
            (62500<<timer_pclk)!=(up ? F1 : F2)) $fatal(1,"rate change entry");
        if (HANDSHAKE) begin
            pclk_change_ok=1; @(negedge clk);
            if (clock_request || pclk_change_ack) $fatal(1,"one permission");
            pclk_change_ok=3; @(negedge clk);
            if (!clock_request) $fatal(1,"no clock request");
            clock_switched=1; @(negedge clk); clock_switched=0;
            if (pclk_change_ack!=3 || clock_request) $fatal(1,"clock handover");
        end
        pulse(1); pclk_change_ok[0]=0;
        repeat(2) @(negedge clk);
        if (ready || pclk_change_ack!=(HANDSHAKE ? 2 : 0)) $fatal(1,"lost rate acknowledgement");
        pulse(2); pclk_change_ok=0;
        if (HANDSHAKE) @(negedge clk);
        if (!ready || pclk_change_ack || (62500<<timer_pclk)!=(up ? F2 : F1))
            $fatal(1,"rate completion");
    endtask

    time quiet=0;
    always @(posedge clk) if (quiet && state==DET_QUIET &&
        (power_down!=2 || tx_elec_idle!=3 || rx_standby || tx_detect_rx || detect_done || link_up))
        $fatal(1,"P1 interrupted");
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        probe(3);
        change_rate(1);
        wait(in_l0); @(negedge clk); enter_sleep=1; @(negedge clk); enter_sleep=0;
        do @(negedge clk); while (power_down!=2);
        if (state!=L1_IDLE || rate!=1) $fatal(1,"Gen2 P1 entry");
        pulse(FIXED ? 1 : 2);
        enable=0; @(posedge clk); quiet=$time;
        @(negedge clk); enable=!ALL_RATES;
        repeat(4) begin
            if (state!=DET_QUIET || rate!=1 || ready || clock_request)
                $fatal(1,"rate changed before lane 0 completed P1");
            @(negedge clk);
        end
        pulse(FIXED ? 2 : 1);
        change_rate(0);
        if (ALL_RATES) begin
            #1040us; @(negedge clk);
            if (state!=DET_QUIET || tx_detect_rx) $fatal(1,"disabled Detect");
            enable=1;
        end
        wait(state==DET_ACTIVE);
        if ($time-quiet<1ms) $fatal(1,"short Detect.Quiet");
        $display("Gen2 to Gen1 in P1, Detect.Quiet %0t",$time-quiet);
        probe(FIXED ? (ALL_RATES ? 2 : 1) : 3);
        $display("PASS x2 W32 P1 lane handoff F1=%0d F2=%0d handshake=%b",F1,F2,HANDSHAKE);
        $finish;
    end
    initial #16ms $fatal(1,"timeout state %0d rate %0d power %0d",state,rate,power_down);
endmodule
