// Enter Compliance is set after eight peer Compliance Receive TS1s.
// The peer selects the rate, but software and EP EIOS can still exit.
module tb_compliance_overlap #(parameter bit ROOT=1);
    import pcie_pkg::*;
    localparam int G=ROOT ? 1 : 2;
    bit clk, rst_n, enter, send_eios;
    bit [1:0] beat;
    bit [2:0] gen=1;
    wire [2:0] target_gen;
    wire [5:0] state;
    wire [3:0] request, run, test_preset;
    wire detect, tx_enable, modified, clear_runs;
    wire ts2, link_pad, lane_pad, disable_pair;
    wire [79:0] last_ts;
    wire finished=tx_enable && (request==OS_EIOS || beat==3);
    wire os_valid=send_eios || (state==POLL_ACTIVE && finished);
    wire [3:0] os_kind=send_eios ? OS_EIOS : OS_TS1;
    wire [79:0] ts={{4{TS1_ID}},8'h10,2'b00,rate_mask(G[2:0]),1'b0,8'd32,PAD,PAD,COM};
    int before_change, after_test, idle_ns;
    always #1 clk=!clk;
    always @(posedge clk) begin
        gen<=target_gen;
        beat<=!tx_enable || finished ? 0 : beat+1'b1;
        if (finished && request==OS_EIOS) begin
            if (state==POLL_EIOS) before_change++;
            if (state==POLL_DRAIN) after_test++;
        end
        if (state==POLL_RETURN) idle_ns+=gen==1 ? 16 : 8;
    end
    pcie_ts_watch watch(
        .clk,.rst_n,.clear(clear_runs),.legacy(1'b1),.check_retimers(1'b0),.state,
        .os_valid,.inverted(1'b0),.pad_link(1'b1),.pad_lane(1'b1),
        .os_kind,.ts,.keep(4'b0),.run,.ts2,.link_pad,.lane_pad,.disable_pair,.last(last_ts));
    pcie_ltssm #(.LANES(1),.ROOT_PORT(ROOT)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed(3'd5),.retrain(1'b0),.link_disable(1'b0),
        .hot_reset(1'b0),.dl_active(1'b0),.recovery_req(1'b0),.received_dllp(1'b0),
        .disable_bypass(1'b0),.auto_speed_disable(1'b0),.extended_sync(1'b0),.force_eq(1'b0),
        .select_deemphasis(1'b1),.enter_compliance(enter),.modified_compliance(1'b0),
        .compliance_sos(1'b0),.compliance_preset(4'd7),.tx_margin(3'b0),.loop_end(1'b0),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),.clock_request(1'b0),.target_pclk(5'(gen-1)),
        .pclk_rate(5'(gen-1)),.gen,
        .at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready(1'b1),.detect_done(detect),.detected(1'b1),.rx_elec_idle(1'b0),
        .rx_valid(1'b1),.os_valid,.inverted(1'b0),.ts2,.link_pad,.lane_pad,.disable_pair,
        .os_kind,.os_tail(4'b0),.run,.idles(4'b0),.last_ts,.set_start(|tx_enable && beat==0),
        .finished,.stream_paused(1'b0),
        .packet_start(1'b0),.sent(request),.eq_accepted(1'b1),.setting_error(1'b0),
        .state,.target_gen,.detect,.tx_enable,.clear_runs,.request,.modified,.test_preset);
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wait(run==8); @(negedge clk); enter=1;
        wait(state==POLL_COMPLIANCE); @(negedge clk);
        if (gen!=G || !modified || request!=OS_PATTERN || before_change!=G-1 ||
            (G==2 && test_preset!=0)) $fatal(1,"peer selection Gen%0d",gen);
        // Release between pattern boundaries. On an EP the configuration
        // register stays set until the LTSSM acknowledges the peer EIOS.
        enter=!ROOT; send_eios=!ROOT;
        @(negedge clk); send_eios=0;
        repeat(3) @(negedge clk);
        if (state!=POLL_DRAIN) $fatal(1,"RP=%b stuck in state %0d",ROOT,state);
        enter=0;
        wait(state==POLL_ACTIVE); @(negedge clk);
        if (gen!=1 || after_test!=8 || idle_ns<=1000000 || idle_ns>2000000)
            $fatal(1,"return Gen%0d EIOS=%0d idle_ns=%0d",gen,after_test,idle_ns);
        $display("PASS RP=%b peer Gen%0d, concurrent software entry, EIOS=%0d idle_ns=%0d",
                 ROOT,G,after_test,idle_ns);
        $finish;
    end
    initial #500000 $fatal(1,"timeout state=%0d",state);
endmodule
