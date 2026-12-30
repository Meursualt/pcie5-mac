// Ordinary x2 Detect.Quiet. Start four Gen1 clocks before the 1 ms
// settling threshold or the 12 ms deadline with a carrier present.
module proof_p2 #(parameter bit ROOT=0) (
    input logic clk, input logic [1:0] idle, reply
);
    import pcie_pkg::*;
    localparam int MS=63500, LIMIT=12*MS;
    wire [5:0] state;
    wire [3:0] target_power, power_down, rate;
    wire [2:0] target_gen;
    wire [1:0] detected, tx_enable, tx_elec_idle, tx_detect_rx;
    wire pipe_ready, detect, detect_done;

    // Each power command gets independent, arbitrarily delayed replies.
    // Always report absent on detection to exercise the next Quiet interval.
    logic [1:0] owed=0;
    wire [1:0] phy_status=(reply & owed) | tx_detect_rx;
    always_ff @(posedge clk)
        owed<=target_power!=power_down ? '1 : owed & ~reply;

    pcie_pipe #(.LANES(2)) pipe_ctl(
        .clk,.rst_n(1'b1),.target_gen,.target_power,.detect,.tx_enable,.phy_status,
        .pclk_change_ok('0),.clock_switched('0),.rx_status('0),.ready(pipe_ready),
        .detect_done,.detected,.rate,.power_down,.tx_detect_rx,.tx_elec_idle);
    pcie_ltssm #(.LANES(2),.ROOT_PORT(ROOT),.ASYNC_DETECT(1)) dut(
        .clk,.rst_n(1'b1),.enable(1'b1),.gen(3'd1),.state,.target_gen,.target_power,
        .detect,.tx_enable,.pipe_ready,.at_p1(power_down==2),.detect_done,.detected,
        .clock_request('0),.pclk_rate('0),.target_pclk('0),.rx_elec_idle(idle),
        .target_speed(3'd1),.retrain('0),.link_disable('0),.hot_reset('0),.dl_active('0),
        .recovery_req('0),.received_dllp('0),.disable_bypass('0),.auto_speed_disable('0),
        .extended_sync('0),.force_eq('0),.select_deemphasis('0),.enter_compliance('0),
        .modified_compliance('0),.compliance_sos('0),.compliance_preset('0),.tx_margin('0),
        .loop_end('0),.pm_rx_pending(1'b0),.framing_error(1'b0),
            .enter_sleep('0),.enter_l2('0),.wake_link('0),.rx_valid('0),
        .os_valid('0),.os_kind('0),.os_tail('0),.inverted('0),.ts2('0),.link_pad('0),
        .lane_pad('0),.disable_pair('0),.run('0),.idles('0),.last_ts('0),.set_start('0),
        .finished('0),.stream_paused('0),.packet_start('0),.sent('0),.eq_accepted('0),.setting_error('0));

    logic first=1;
    logic settling;
    logic [1:0] previous, seen_idle=0;
    wire quiet=state==DET_QUIET;
    wire probing=state==DET_ACTIVE;
    always_comb if (first) begin
        assume(quiet && dut.ticks==(settling ? MS : LIMIT)-4 && &dut.rx_termination);
        assume(dut.wait_gen1==settling && dut.gen1_samples==7 && !dut.wake_detect && !dut.p2_probe);
        assume(previous==dut.idle_q && !(&previous));
        assume(pipe_ctl.state==1 && !power_down && !rate && !tx_detect_rx && !detected);
        assume(!pipe_ctl.active_q && !pipe_ctl.delay_count && !pipe_ctl.beat);
    end

    // P1 wins the first all-idle sample, even on the deadline. With
    // continuous activity only a new lane or timeout can start a P2 probe.
    // Independent history: a lane with a new carrier has been idle
    // at least once since this Quiet interval started.
    wire fresh=|((seen_idle | previous) & ~idle);
    wire ready=!settling || dut.ticks>=MS;
    wire due=dut.ticks>=LIMIT;
    wire p1=power_down==2;
    wire launch_p1=ready && !power_down && quiet && &idle;
    wire advance=ready && !owed && !launch_p1 && (due || (p1 ? !(&idle) : fresh));
    logic split=0, timeout_probe=0, pulse=0;
    always_ff @(posedge clk) begin
        first<=0;
        previous<=idle;
        if (detect_done) settling<=0;
        seen_idle<=quiet ? seen_idle | previous : 0;
        if (!ready && previous==2 && !idle) pulse<=1;
        if (p1 && owed==2 && !(&idle)) split<=1;
        if (quiet && advance) timeout_probe<=!power_down && due && !fresh;
        if (!first) begin
            assert(power_down==$past(target_power));
            if ($past(probing && pipe_ready)) assert(&tx_detect_rx);
            if ($past(quiet && !advance && !due)) assert(dut.ticks==$past(dut.ticks)+1);
            if ($past(quiet && !advance && due)) assert(due);
            if ($past(detect_done)) assert(quiet && !dut.ticks);
        end
    end

    always_comb begin
        assert(quiet || probing);
        assert(dut.wait_gen1==settling && dut.gen1_samples==7 && dut.idle_q==previous);
        if (quiet && !p1) assert(dut.wake_detect==(seen_idle & ~previous));
        assert(&dut.rx_termination && !tx_enable && &tx_elec_idle && !rate && target_gen==1);
        assert(detect==probing && !detected);
        assert(dut.next==((quiet ? advance : !detect_done) ? DET_ACTIVE : DET_QUIET));
        assert(!power_down || p1 || power_down==3);
        assert(target_power==(power_down ? power_down : probing ? 3 : launch_p1 ? 2 : 0));
        assert(dut.p2_probe==(target_power==3));

        // Only track the power handoff here. formal/pipe.sv checks the
        // per-lane detection response and release synchronizers.
        assert(!pipe_ctl.active_q && !pipe_ctl.delay_count && !pipe_ctl.beat);
        if (owed) begin
            assert(pipe_ctl.state==3 && pipe_ctl.pending==owed && !pipe_ready);
            assert(power_down==(quiet ? 2 : 3));
        end else if (quiet || !power_down) assert(pipe_ctl.state==1);
        else assert(pipe_ctl.state==1 || (pipe_ctl.state>=4 && pipe_ctl.state<=6));
        assert(tx_detect_rx=={2{pipe_ctl.state==4}});
        if (|tx_detect_rx) assert(probing && power_down && !owed);

        cover(quiet && !settling && !power_down && !due && previous==2 && !idle && advance);
        cover(quiet && settling && dut.ticks==MS && pulse && seen_idle==2 && !previous && !idle && advance);
        cover(quiet && settling && dut.ticks==MS && pulse && seen_idle==2 && previous==2 && idle==2 && !advance);
        cover(&tx_detect_rx && p1 && split);
        cover(&tx_detect_rx && timeout_probe && power_down==3 && &idle);
        cover(quiet && power_down==3 && dut.ticks==1 && previous==2 && !idle && advance);
    end
endmodule
