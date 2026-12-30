// Disabled to the first receiver detection. Native 32-bit PIPE, two pins.
module proof_p1 #(parameter bit ROOT=0) (
    input logic clk, backoff, link_disable, accept_clock,
    input logic [1:0] eios, idle, grant, reply, receiver
);
    import pcie_pkg::*;
    // Independent board budget, in 16 ns ticks.
    localparam int MS=63500;
    localparam int TAIL=82; // Nominal quarter ns after EIOS.
    wire [5:0] state;
    wire [3:0] power_down, rate, target_power;
    wire [2:0] gen=rate[2:0]+1'b1;
    wire [2:0] target_gen;
    wire [4:0] pclk_rate, timer_pclk;
    wire [1:0] active, tx_enable, tx_elec_idle, tx_detect_rx, detected, pclk_change_ack;
    wire pipe_ready, clock_request, detect, detect_done;

    // First EIOS after our own disable sequence, or a cut within the
    // long Gen1 backoff following an early release of Disabled.
    logic first=1;
    wire late=first && backoff;
    wire [1:0] event_pins=first && !backoff ? eios : 0;
    logic [1:0] meta, sync, previous, seen;
    always_ff @(posedge clk) begin
        first<=0;
        meta<=idle;
        sync<=meta;
        previous<=sync;
        if (first) seen<=event_pins & active;
    end

    // Independent PHY. Grant persists until the lane returns PhyStatus
    // after clock acknowledgement. Power and detection start fresh rounds.
    typedef enum logic [2:0] {OLD, CHANGE, GEN1, POWER, ARMED, PROBE, REPORT, STOP} phase_t;
    phase_t saved;
    wire phase_t phase=first ? (backoff ? GEN1 : OLD) : saved;
    logic [1:0] held=0, owed=0, result;
    logic switched=0;
    wire [1:0] pclk_change_ok=phase!=CHANGE ? 0 : switched ? owed : held | grant;
    wire switch_now=phase==CHANGE && !switched && &pclk_change_ok && accept_clock;
    wire [1:0] phy_status=phase==CHANGE && !switched ? 0 : reply & owed;
    wire [1:0] remaining=owed & ~phy_status;
    wire [5:0] rx_status={1'b0,{2{receiver[1]}},1'b0,{2{receiver[0]}}};

    pcie_pipe #(.LANES(2)) pipe_ctl(
        .clk,.rst_n(1'b1),.target_gen,.target_power,.detect,.tx_enable,.phy_status,
        .pclk_change_ok,.clock_switched(switch_now),.clock_request,.pclk_change_ack,
        .rx_status,.ready(pipe_ready),.detect_done,.detected,.rate,.power_down,
        .pclk_rate,.timer_pclk,.tx_detect_rx,.tx_elec_idle);

    pcie_ltssm #(.LANES(2),.ROOT_PORT(ROOT)) dut(
        .clk,.rst_n(1'b1),.enable(1'b1),.link_disable,.gen,.state,.active,.target_gen,
        .target_power,.detect,.tx_enable,.pipe_ready,.at_p1(power_down==2),.detect_done,.detected,
        .clock_request,.pclk_rate(timer_pclk),.target_pclk(pclk_rate),.rx_elec_idle(sync),
        .os_valid(event_pins),.os_kind({2{pcie_pkg::OS_EIOS}}),.os_tail('0),.target_speed(3'd5),
        .retrain('0),.hot_reset('0),.dl_active('0),.recovery_req('0),.received_dllp('0),
        .disable_bypass('0),.auto_speed_disable('0),.extended_sync('0),.force_eq('0),
        .select_deemphasis('0),.enter_compliance('0),.modified_compliance('0),.compliance_sos('0),
        .compliance_preset('0),.tx_margin('0),.loop_end('0),.pm_rx_pending(1'b0),.framing_error(1'b0),
            .enter_sleep('0),.enter_l2('0),
        .wake_link('0),.rx_valid('0),.inverted('0),.ts2('0),.link_pad('0),.lane_pad('0),
        .disable_pair('0),.run('0),.idles('0),.last_ts('0),.set_start(1'b0),.finished('0),.stream_paused('0),
        .packet_start('0),.sent('0),.eq_accepted('0),.setting_error('0));

    always_comb if (first) begin
        assume(power_down==0 && pipe_ctl.state==1 && pipe_ctl.pending==0);
        assume(!pipe_ctl.clock_done && !pclk_change_ack && timer_pclk==rate);
        assume(!pipe_ctl.active_q && !pipe_ctl.delay_count && !pipe_ctl.beat);
        assume(&dut.rx_termination);
        if (backoff) begin
            assume(state==DET_QUIET && rate==0 && dut.wait_gen1 && dut.gen1_samples==7);
            assume(dut.ticks==MS-1 || dut.ticks==12*MS-1);
        end else begin
            assume(state==DISABLED && rate>=1 && rate<=4 && dut.count==(rate==1 ? 19 : 18));
            assume(!dut.disabled_seen && !dut.disabled_exit && !dut.quiet && !dut.gen1_samples);
            assume(|(active & eios));
        end
    end

    logic [1:0] sampled=0;
    wire [1:0] age=late ? 3 : sampled;
    wire disabled=state==DISABLED;
    wire quiet=state==DET_QUIET;
    wire downshift=phase==OLD && (!disabled || dut.quiet>=TAIL);
    wire settled=!quiet || !dut.wait_gen1 || dut.ticks>=MS;
    wire launch=phase==GEN1 && age>=2 && settled && &sync;
    wire start=phase==ARMED && state==DET_ACTIVE;
    wire wake=age>=2 && |(active & (age==2 ? seen : previous) & ~sync);
    wire leave=ROOT ? !link_disable : wake;
    wire available=phase==OLD ? !downshift : phase==GEN1 ? !launch : phase==ARMED;
    wire advance=available && settled && (dut.ticks>=12*MS || (phase==ARMED && !(&sync)));

    // A single witness must split all three replies and restart RX
    // before the outstanding P1 lane has acknowledged.
    logic [2:0] split=0;
    always_ff @(posedge clk) begin
        if (phase==CHANGE && owed==1) split[0]<=1;
        if (phase==POWER && owed==2 && !(&sync)) split[1]<=1;
        if (phase==PROBE && owed==1) split[2]<=1;
        if (phase==GEN1 && age<3) sampled<=age+1'b1;
        else sampled<=age;
        held<=pclk_change_ok;
        switched<=switch_now || (switched && phase==CHANGE);
        owed<=downshift || launch || start ? '1 : remaining;
        case (phase)
            OLD: saved<=downshift ? CHANGE : OLD;
            CHANGE: saved<=switched && !owed ? GEN1 : CHANGE;
            GEN1: saved<=launch ? POWER : GEN1;
            POWER: saved<=remaining ? POWER : ARMED;
            ARMED: saved<=start ? PROBE : ARMED;
            PROBE: saved<=remaining ? PROBE : REPORT;
            default: saved<=STOP;
        endcase
        if (phase==PROBE) result<=(result & ~phy_status) | (receiver & phy_status);
    end

    always_comb if (phase!=STOP) begin
        assert(disabled || quiet || state==DET_ACTIVE);
        assert(&dut.rx_termination && !tx_enable && &tx_elec_idle);
        assert(!pipe_ctl.active_q && !pipe_ctl.delay_count && !pipe_ctl.beat);
        assert(pipe_ctl.state==(phase==CHANGE ? 2 : phase==POWER ? 3 :
                               phase==PROBE ? 4 : phase==REPORT ? 5 : 1));
        assert(pipe_ctl.pending==owed && (phase==CHANGE || phase==POWER || phase==PROBE || !owed));
        assert(pipe_ready==available && detect==(state==DET_ACTIVE));
        assert(target_gen==(phase==OLD && !downshift ? gen : 1));
        assert(phase==OLD ? rate>=1 && rate<=4 && timer_pclk==rate : rate==0);
        assert(clock_request==(phase==CHANGE && !switched && &pclk_change_ok));
        assert(pclk_change_ack==(switched ? held : 0));
        if (phase==CHANGE) begin
            assert(pipe_ctl.clock_done==switched);
            assert(switched ? timer_pclk==0 && (held & owed)==owed : timer_pclk!=0 && &owed);
        end
        if (phase==OLD) assert(!switched && !held);
        assert(phase>=GEN1 || age==0);
        assert(phase<=GEN1 || age==3);
        assert(dut.gen1_samples==((1<<age)-1));
        assert(target_power==(phase>=POWER || launch ? 2 : 0));
        assert(power_down==(phase>=POWER ? 2 : 0));
        if (disabled) begin
            assert(dut.count>=(rate==1 ? 19 : 18) && (ROOT || !dut.disabled_exit));
            if (!first) assert(seen && dut.disabled_seen==seen);
            if (age==3) assert(dut.idle_q==previous);
            assert(dut.next==(leave ? DET_QUIET : DISABLED));
        end
        if (quiet) assert(dut.next==(advance ? DET_ACTIVE : DET_QUIET));
        if (state==DET_ACTIVE) assert(phase>=GEN1 && (phase==REPORT || dut.next==DET_ACTIVE));
        if (phase>=PROBE) begin
            assert(state==DET_ACTIVE);
            assert(((detected ^ result) & ~owed)==0);
        end
        assert(tx_detect_rx=={2{phase==PROBE}} && detect_done==(phase==REPORT));
        if (phase==REPORT) assert(dut.next==(&result ? POLL_ACTIVE : |result ? DET_WAIT : DET_QUIET));
        cover(disabled && phase==OLD && rate==4 && downshift);
        cover(quiet && dut.wait_gen1 && dut.ticks==MS-1 && age==3 && &sync && !power_down);
        cover(quiet && dut.wait_gen1 && dut.ticks==MS && launch);
        cover(state==DET_ACTIVE && launch);
        cover(disabled && launch);
        cover(phase==REPORT && &split && result==1);
        if (!ROOT) begin
            cover(disabled && age==2 && seen==1 && active==3 && sync==2 && leave);
            cover(disabled && age==2 && seen==1 && active==3 && sync==1 && !leave);
            cover(disabled && age==3 && seen==1 && active==3 && previous==1 && !sync && leave);
        end
    end

    always_ff @(posedge clk) if (!first && $past(phase<REPORT)) begin
        assert(state==$past(dut.next));
        if ($past(disabled && leave)) begin
            assert(dut.wait_gen1==($past(age)<2));
            assert(!dut.ticks && !dut.prescale);
        end
        if ($past(disabled && !leave && dut.quiet<TAIL))
            assert(dut.quiet==$past(first ? 0 : dut.quiet+(24'd64>>timer_pclk)));
        if ($past(quiet && !advance)) begin
            assert(dut.wait_gen1==$past(dut.wait_gen1));
            if ($past(dut.ticks)<12*MS)
                assert({dut.ticks,dut.prescale}==$past({dut.ticks,dut.prescale}+(28'd64>>timer_pclk)));
            else assert(dut.ticks>=12*MS);
        end
    end
endmodule
