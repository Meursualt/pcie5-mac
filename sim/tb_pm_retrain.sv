// Link Control.Retrain Link competes with the EIOS ending PCI-PM L1 negotiation.
// MODE 1 enters L2, 2 loses the Link on L1 exit, 3 also writes during Detect.
// Write one beat before the peer EIOS, on EIOS, in PM_EXIT or in PM_EIOS.
module tb_pm_retrain #(parameter int MODE=0, PHASE=0);
    timeunit 1ns;
    timeprecision 1ns;
    import pcie_pkg::*;
    bit clk, rst_n, write, request_pm, eios, idle, disabled;
    wire retrain, got_eios, enter_sleep, enter_l2, ack_only, irq;
    wire [31:0] rdata;
    bit [1:0] beat;
    bit [3:0] previous=2;
    wire [5:0] state;
    wire [3:0] request, target_power, power_down;
    wire [2:0] target_gen;
    wire [1:0] tx_enable, tx_detect_rx, tx_elec_idle, detected;
    wire [15:0] lane_id;
    wire detect, detect_done, pipe_ready, in_l0, stop_stream, link_up, tx_step, pclk_stop_ok;
    wire finished=tx_step && (beat==3 || request==OS_DATA || request==OS_EIOS);
    wire [1:0] phy_status=tx_detect_rx | {2{previous!=power_down}};
    always #8 clk=!clk;
    always @(posedge clk) begin
        previous<=power_down;
        beat<=!tx_step || finished ? 0 : beat+1'b1;
    end
    pcie_pipe #(.LANES(2)) pipe_ctl(
        .clk,.rst_n,.target_gen,.target_power,.detect,.tx_enable,.phy_status,
        .rx_status(6'b011011),
        .pclk_change_ok(2'b0),.clock_switched(1'b0),
        .ready(pipe_ready),.detect_done,.detected,.power_down,.tx_elec_idle,.tx_detect_rx,.tx_step);

    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire pad=polling || state==CFG_WIDTH_START || state==CFG_WIDTH_ACCEPT;
    wire ts2=state==POLL_CONFIG || state==CFG_COMPLETE || state==RC_CONFIG;
    wire train=tx_step && (request==OS_TS1 || request==OS_TS2);
    wire [159:0] last_ts;
    for (genvar i=0;i<2;i++)
        assign last_ts[80*i+:80]={40'd0,8'd2,8'd32,lane_id[8*i+:8],8'd0,COM};
    pcie_ltssm #(.LANES(2),.ROOT_PORT(1),.MAX_GEN(1)) training(
        .clk,.rst_n,.enable(!disabled),.target_speed(3'd1),.retrain,
        .link_disable(1'b0),.hot_reset(1'b0),.dl_active(link_up),
        .recovery_req(1'b0),.received_dllp(1'b0),.disable_bypass(1'b0),
        .auto_speed_disable(1'b0),.extended_sync(1'b0),.force_eq(1'b0),.select_deemphasis(1'b0),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'd0),.tx_margin(3'd0),.loop_end(2'b0),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep,.enter_l2,.got_eios,.wake_link(1'b0),
        .pclk_stop_ok,.clock_request(1'b0),.target_pclk(5'd0),
        .pclk_rate(5'd0),.gen(3'd1),
        .at_p1(power_down==2),.pipe_ready,.detect_done,.detected,.rx_elec_idle({2{idle}}),.rx_valid({2{!idle}}),
        .os_valid({2{train || eios}}),.inverted(2'd0),.ts2({2{ts2}}),.link_pad({2{polling}}),
        .lane_pad({2{pad}}),.disable_pair(2'd0),.os_tail(8'd0),
        .os_kind({2{eios ? pcie_pkg::OS_EIOS : ts2 ? pcie_pkg::OS_TS2 : pcie_pkg::OS_TS1}}),
        .run(train ? 8'h88 : 8'h00),.idles(4'd8),.last_ts,.set_start(tx_step && beat==0),.finished,.stop_stream,
        .stream_paused(stop_stream && tx_step),.packet_start(1'b0),.sent(request),
        .eq_accepted(2'd3),.setting_error(2'd0),.state,.target_gen,.target_power,
        .detect,.tx_enable,.lane_id,.link_up,.in_l0,.request);
    pcie_pm #(.ROOT_PORT(1)) pm(
        .clk,.rst_n,.tick_us(1'b0),.dl_active(link_up),.in_l0,.d3hot(1'b0),
        .turn_off_seen(MODE==1),.turn_off_ack(MODE==1),.outstanding(1'b0),
        .transactions_pending(1'b0),.tl_pending(1'b0),.have_fc(1'b1),
        .rx_pm_l1(request_pm && MODE!=1),.rx_pm_l23(request_pm && MODE==1),.rx_pm_ack(1'b0),.rx_pm_aspm(1'b0),
        .got_eios,.idle_reached(state==L1_ENTRY || state==L2_IDLE),.pclk_rate(5'd0),.reply_ready(1'b1),
        .ack_only,.enter_sleep,.enter_l2);
    pcie_config #(.ROOT_PORT(1),.LANES(2),.MAX_GEN(1)) cfg(
        .clk,.rst_n,.hot_reset(1'b0),.state,.gen(3'd1),.link_width(5'd2),
        .link_up,.dl_up(link_up),.dl_active(link_up),.retrain,.legacy_irq(irq),
        .write,.addr(12'h070),.be(4'h3),.wdata(32'h420),.rdata,
        .eq_event(3'b0),.bw_event(2'b0),.pme(1'b0));
    bit issued;
    always @(posedge clk) begin
        if (write) issued<=1;
        if (issued && ((state>=PM_EXIT && state<=L1_IDLE) || state==PM_WAIT) && !rdata[27])
            $fatal(1,"Training cleared at state %0d",state);
        if (state==L2_IDLE && (retrain || rdata[27])) $fatal(1,"retrain survived L2 entry");
    end
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wait(in_l0);
        @(negedge clk); request_pm=1;
        @(negedge clk); request_pm=0;
        wait(ack_only);
        repeat(8) @(negedge clk);
        write=PHASE==0;
        @(negedge clk); write=PHASE==1; eios=1;
        @(negedge clk); write=PHASE==2; eios=0; idle=1;
        if (state!=PM_EXIT) $fatal(1,"PM handshake interrupted");
        @(negedge clk); write=PHASE==3;
        if (state!=PM_EIOS) $fatal(1,"missing local EIOS");
        @(negedge clk); write=0;
        if (MODE==1) begin
            wait(state==L2_IDLE && pclk_stop_ok);
            @(negedge clk);
            idle=0;
        end else begin
            wait(state==L1_IDLE && power_down==2 && pipe_ready);
            repeat(3) @(negedge clk);
            if (state!=RC_LOCK || !retrain) $fatal(1,"L1 wake state=%0d retrain=%b",state,retrain);
            idle=0; disabled=MODE>=2;
        end
        if (MODE!=0) begin
            wait(state==DET_QUIET);
            idle=1;
            repeat(3) @(negedge clk);
            if (link_up || retrain || rdata[27]) $fatal(1,"old command after DL_Down");
            if (MODE==3) begin
                write=1; @(negedge clk); write=0;
                repeat(3) @(negedge clk);
                if (!retrain || !rdata[27]) $fatal(1,"new command lost in Detect");
            end
            disabled=0;
            wait(power_down==2 && pipe_ready);
            @(negedge clk); idle=0;
        end
        wait(in_l0);
        if (MODE==1 || MODE==2) begin
            repeat(16) begin
                @(negedge clk);
                if (!in_l0 || retrain || rdata[27] || rdata[30] || irq) $fatal(1,"stale retrain");
            end
            $display("PASS mode %0d: no stale Retrain Link after reconnect",MODE);
            $finish;
        end
        @(negedge clk);
        if (!retrain || !rdata[27] || irq) $fatal(1,"premature retrain completion");
        wait(state==RC_EXIT);
        wait(in_l0);
        repeat(16) begin
            @(negedge clk);
            if (!in_l0 || retrain || rdata[27] || rdata[30]!=(MODE==0) || irq!=(MODE==0))
                $fatal(1,"retrain completion %h",rdata);
        end
        $display("PASS mode %0d: Retrain Link, directed Recovery, bandwidth IRQ=%b",MODE,irq);
        $finish;
    end
    initial #500us $fatal(1,"stalled at state %0d",state);
endmodule
