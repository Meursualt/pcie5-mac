// Split P1/P2 acknowledgements, with synchronized local or remote wake
// while the second lane still owes PhyStatus.
module tb_pipe_pm_wake #(parameter bit ROOT=1, LOCAL=0, BACKOFF=0, AGAIN=0, ASYNC_DETECT=AGAIN);
    timeunit 1ns;
    timeprecision 1ns;
    import pcie_pkg::*;
    bit clk, rst_n, enter_sleep, enter_l2, manual, pulse;
    bit [1:0] idle, reply, beat;
    bit [1:0] found=3;
    bit stalled=BACKOFF;
    bit [3:0] previous=2;
    wire [5:0] state;
    wire [3:0] request, target_power, power_down;
    wire [2:0] target_gen;
    wire [1:0] tx_enable, tx_detect_rx, tx_elec_idle, detected;
    wire [15:0] lane_id;
    wire detect, detect_done, pipe_ready, in_l0, stop_stream, link_up, tx_step, pclk_stop_ok;
    wire finished=tx_step && (beat==3 || request==OS_DATA || request==OS_EIOS);
    wire [1:0] phy_status=manual ? reply : tx_detect_rx | {2{previous!=power_down}};
    always #8 clk=!clk;
    always @(posedge clk) begin
        previous<=power_down;
        beat<=!tx_step || finished ? 0 : beat+1'b1;
    end
    pcie_pipe #(.LANES(2)) pipe_ctl(
        .clk,.rst_n,.target_gen,.target_power,.detect,.tx_enable,.phy_status,
        .rx_status({found[1] ? 3'b011 : 3'b000,found[0] ? 3'b011 : 3'b000}),
        .pclk_change_ok(2'b0),.clock_switched(1'b0),
        .ready(pipe_ready),.detect_done,.detected,.power_down,.tx_elec_idle,.tx_detect_rx,.tx_step);

    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire pad=polling || state==CFG_WIDTH_START || (ROOT && state==CFG_WIDTH_ACCEPT);
    wire ts2=state==POLL_CONFIG || state==CFG_COMPLETE || state==RC_CONFIG ||
             (!ROOT && (state==CFG_LANE_WAIT || state==CFG_LANE_ACCEPT));
    wire eios=state==PM_EIOS;
    wire train=!(stalled && state==CFG_WIDTH_ACCEPT) && tx_step && (request==OS_TS1 || request==OS_TS2);
    wire [159:0] last_ts;
    for (genvar i=0;i<2;i++)
        assign last_ts[80*i+:80]={40'd0,8'd2,8'd32,lane_id[8*i+:8],8'd0,COM};
    pcie_ltssm #(.LANES(2),.ROOT_PORT(ROOT),.MAX_GEN(1),.ASYNC_DETECT(ASYNC_DETECT)) training(
        .clk,.rst_n,.enable(1'b1),.target_speed(3'd1),.retrain(1'b0),
        .link_disable(1'b0),.hot_reset(1'b0),.dl_active(link_up),
        .recovery_req(1'b0),.received_dllp(1'b0),.disable_bypass(1'b0),
        .auto_speed_disable(1'b0),.extended_sync(1'b0),.force_eq(1'b0),.select_deemphasis(1'b0),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'd0),.tx_margin(3'd0),.loop_end(2'b0),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep,.enter_l2,.wake_link(LOCAL ? pulse : !ROOT && enter_l2 && manual),
        .pclk_stop_ok,.clock_request(1'b0),.target_pclk(5'd0),
        .pclk_rate(5'd0),.gen(3'd1),
        .at_p1(power_down==2),.pipe_ready,.detect_done,.detected,.rx_elec_idle(idle),.rx_valid({2{!manual}}),
        .os_valid({2{train || eios}}),.inverted(2'd0),.ts2({2{ts2}}),.link_pad({2{polling}}),
        .lane_pad({2{pad}}),.disable_pair(2'd0),.os_tail(8'd0),
        .os_kind({2{eios ? pcie_pkg::OS_EIOS : ts2 ? pcie_pkg::OS_TS2 : pcie_pkg::OS_TS1}}),
        .run(train ? 8'h88 : 8'h00),.idles(4'd8),.last_ts,.set_start(tx_step && beat==0),.finished,.stop_stream,
        .stream_paused(stop_stream && tx_step),.packet_start(1'b0),.sent(request),
        .eq_accepted(2'd3),.setting_error(2'd0),.state,.target_gen,.target_power,
        .detect,.tx_enable,.lane_id,.link_up,.in_l0,.request);

    typedef enum {REMOTE, PULSE, BOTH, EARLY, UNARMED, ARMED} wake_t;
    task automatic sleep(input bit deep, input logic [1:0] first,
                         input wake_t kind, input logic [5:0] expected);
        rst_n=0; manual=0; idle=0; enter_l2=deep;
        repeat(3) @(negedge clk); rst_n=1;
        wait(in_l0); @(negedge clk); enter_sleep=1;
        @(negedge clk); enter_sleep=0;
        wait(eios); @(negedge clk); idle=3; manual=1;
        if (kind==EARLY || kind==UNARMED || kind==ARMED) begin
            // A single local beat on entry, then an electrical idle exit
            // on the last unarmed beat or the first armed beat.
            wait(state==L2_IDLE); @(negedge clk);
            pulse=kind==EARLY; @(negedge clk); pulse=0;
            repeat(kind==ARMED ? 3 : 2) @(negedge clk);
            idle=~first; @(negedge clk); idle=3;
        end
        wait(power_down==(deep ? 3 : 2)); @(negedge clk);
        reply=first; @(negedge clk); reply=0;
        pulse=kind==PULSE || kind==BOTH;
        if (kind==REMOTE || kind==BOTH) idle=~first;
        @(negedge clk); pulse=0;
        repeat(7) @(negedge clk);
        idle=3; repeat(8) @(negedge clk);
        if (pipe_ready || pclk_stop_ok || tx_elec_idle!==3 || state!==(deep ? L2_IDLE : L1_IDLE))
            $fatal(1,"advanced before both lanes acknowledged");
        reply=~first; @(negedge clk); reply=0;
        @(negedge clk);
        if (state!==expected || pclk_stop_ok!==(expected==L2_IDLE))
            $fatal(1,"P%0d kind %0d state %0d expected %0d stop %b",
                deep ? 2 : 1,kind,state,expected,pclk_stop_ok);
        if (expected==L2_WAKE) begin
            repeat(4) @(negedge clk);
            if (state!==L2_WAKE || power_down!==3 || pclk_stop_ok) $fatal(1,"Beacon cut short");
            idle=~first; @(negedge clk);
            if (state!==DET_QUIET || pclk_stop_ok) $fatal(1,"Beacon did not stop");
        end
    endtask
    task automatic width_timeout;
        time start;
        repeat(4) @(negedge clk); rst_n=1;
        wait(state==CFG_WIDTH_ACCEPT); start=$time;
        wait(state==DET_QUIET);
        if ($time-start<2ms) $fatal(1,"short width timeout");
        $display("Width timeout after %0d ns",$time-start);
        @(negedge clk); idle=ROOT ? 2'b01 : 2'b10;
    endtask
    if (AGAIN) begin : retry_p2
        // PIPE 5.1 8.9. Stagger both the assertion and the release.
        task automatic probe(input bit [1:0] result, input logic [5:0] expected);
            wait(&tx_detect_rx);
            #3ns; found=result; reply=1;
            repeat(5) @(negedge clk);
            if (tx_detect_rx!==3 || detect_done) $fatal(1,"lost second P2 lane");
            #2ns; reply=3;
            do @(negedge clk); while (|tx_detect_rx);
            #3ns; reply=2;
            repeat(4) begin
                @(negedge clk);
                if (detect_done || pipe_ready || |tx_detect_rx) $fatal(1,"early P2 release");
            end
            reply=0;
            do @(negedge clk); while (!detect_done);
            if (detected!==result) $fatal(1,"P2 result %b, expected %b",detected,result);
            @(negedge clk);
            if (state!==expected) $fatal(1,"after %b state %0d, expected %0d",result,state,expected);
        endtask
        task automatic dwell(input logic [5:0] from_state, to_state);
            time start;
            start=$time;
            while (state==from_state) begin
                if (|tx_detect_rx || (!manual && (power_down!=0 || target_power!=0 || tx_elec_idle!==3)))
                    $fatal(1,"retriggered by old carrier");
                @(negedge clk);
            end
            // At 62.5 MHz the transition follows the last timer tick.
            if (state!==to_state || $time-start!=time'(12192us+16ns))
                $fatal(1,"left state %0d after %0t",from_state,$time-start);
        endtask
        always @(posedge clk)
            if (manual && state<=DET_REPEAT && (power_down!=3 || tx_elec_idle!==3 || link_up))
                $fatal(1,"left P2 during detection");
        initial begin
            if (BACKOFF) begin
                // Width negotiation failed. One lane keeps transmitting
                // so there is no two-way idle interval for P1.
                width_timeout();
                stalled=0;
                if (ROOT) begin
                    // The second lane becomes active before Quiet expires.
                    repeat(4) @(negedge clk);
                    idle=0; @(negedge clk);
                end else dwell(DET_QUIET,DET_ACTIVE);
                if (state!=DET_ACTIVE || target_power!=3 || |tx_detect_rx)
                    $fatal(1,"no P2 detection after width timeout, state %0d",state);
                idle=2;
            end else begin
                sleep(1,2'b01,REMOTE,DET_QUIET);
                idle=2; manual=0;
                wait(power_down==0);
            end
            wait(power_down==3 && pipe_ready); @(negedge clk); manual=1;
            probe(0,DET_QUIET);
            repeat(8) @(negedge clk);
            if (state!=DET_QUIET || power_down!=3) $fatal(1,"old carrier retriggered");
            idle=0; @(negedge clk);
            if (state!=DET_ACTIVE) $fatal(1,"new lane did not wake Detect");
            probe(1,DET_WAIT);
            dwell(DET_WAIT,DET_REPEAT);
            probe(2,DET_QUIET);
            dwell(DET_QUIET,DET_ACTIVE);
            probe(3,POLL_ACTIVE);
            manual=0; wait(in_l0);
            if (!link_up || power_down!=0) $fatal(1,"P2 retry failed to retrain");
            $display("PASS P2 x2: absent, new carrier, partial, mismatch, timeout and L0");
            $finish;
        end
    end else
    // Width negotiation times out. Sample one slot with both lanes idle,
    // then let the peer restart while the second P1 confirmation is pending.
    if (BACKOFF) initial begin
        width_timeout();
        repeat(20) begin
            @(negedge clk);
            if (state!=DET_QUIET || power_down!=0 || |tx_detect_rx || !(&tx_elec_idle))
                $fatal(1,"P1 before last RX idle");
        end
        idle=3; manual=1;
        @(negedge clk); idle=0; stalled=0;
        if (power_down!=2 || pipe_ready) $fatal(1,"missed transient idle");
        reply=ROOT ? 2'b10 : 2'b01;
        @(negedge clk); reply=0;
        repeat(8) begin
            @(negedge clk);
            if (power_down!=2 || pipe_ready || |tx_detect_rx) $fatal(1,"missing lane ACK");
        end
        reply=ROOT ? 2'b01 : 2'b10;
        @(negedge clk); manual=0; reply=0;
        wait(&tx_detect_rx);
        if (power_down!=2 || !(&tx_elec_idle)) $fatal(1,"detection outside P1");
        wait(in_l0);
        if (!link_up || power_down!=0) $fatal(1,"failed retraining");
        $display("PASS x2 width timeout, one idle slot and split P1 confirmations, ROOT=%b",ROOT);
        $finish;
    end else initial begin
        if (LOCAL) begin
            sleep(0,2'b10,PULSE,RC_LOCK);
            sleep(1,2'b01,PULSE,ROOT ? DET_QUIET : L2_WAKE);
            sleep(1,2'b10,EARLY,ROOT ? DET_QUIET : L2_WAKE);
            if (!ROOT) sleep(1,2'b10,BOTH,DET_QUIET);
            sleep(1,2'b01,UNARMED,L2_IDLE);
            sleep(1,2'b01,ARMED,DET_QUIET);
        end else begin
            sleep(0,2'b10,REMOTE,RC_LOCK);
            sleep(1,2'b01,REMOTE,DET_QUIET);
            sleep(1,2'b10,REMOTE,ROOT ? L2_IDLE : DET_QUIET);
        end
        $display("PASS PIPE wake during P1/P2 entry, delayed lane Ack, ROOT=%0b LOCAL=%0b",ROOT,LOCAL);
        $finish;
    end
    initial #(AGAIN ? (BACKOFF ? 40ms : 26ms) : BACKOFF ? 3ms : 500us) $fatal(1,"timeout state %0d power %0d",state,power_down);
endmodule
