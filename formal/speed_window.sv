// Base 5.0 4.2.6.4.3. Measure the physical PCLK independently in
// quarter ns. The clock runs continuously with a handover interval
// between the two periods. Acknowledgement may lag by any cycle count.
module proof_speed_window (
    input logic clk, rate_set, grant, switch_now, clock_switched, phy_busy,
    input logic [2:0] old_gen, gen, old_code, code,
    input logic [5:0] final_beat,
    input logic [6:0] handover,
    input logic [21:0] prefix
);
    import pcie_pkg::*;
    // PIPE 5.1 Table 3-1. Code 0 is 62.5 MHz, code 6 is 4 GHz.
    function automatic bit legal(input int w, input logic [2:0] g,c);
        if (g<1 || g>5) return 0;
        if (w==8) return c>=g+1 && c<=6;
        if (w==16) return c>=g && c<=(g<=2 ? 3 : g==3 ? 4 : g);
        return c==g-1 || (g<=2 && c==2) || (g==3 && c==3);
    endfunction

    // At +2.03% period error the 980 us guard expires before 1 ms.
    localparam int MAX_IDLE=3920000;
    wire [6:0] old_p=7'd64>>old_code, p=7'd64>>code;
    wire [6:0] shortest=old_p<p ? old_p : p, longest=old_p>p ? old_p : p;
    wire [17:0] plan={old_gen,gen,old_code,code,final_beat};
    logic [17:0] saved_plan;
    logic sampled=0;
    always_ff @(posedge clk) begin
        sampled<=1;
        saved_plan<=plan;
    end
    always_comb begin
        if (sampled) assume(plan==saved_plan);
        assume(handover>=shortest && handover<=longest);
    end
    for (genvar i=0;i<3;i++) begin : width
        localparam int W=8<<i;
        wire [5:0] state;
        wire [1:0] tx_enable;
        // Model PIPE's persistent request. Physical switching occurs once
        // during that request. The timer code changes only after the ACK.
        logic requested=0, changed=0, confirmed=0;
        wire clock_request=state==RC_SPEED && !confirmed && (requested || grant);
        wire change=clock_request && !changed && switch_now;
        wire ack=clock_request && (changed || change) && clock_switched;
        wire [2:0] applied=confirmed ? code : old_code;
        wire pipe_ready=!phy_busy && !clock_request && applied==code;
        wire [6:0] period=changed ? p : change ? handover : old_p;
        wire [6:0] low=clock_request ? shortest : confirmed ? p : old_p;
        wire [6:0] high=clock_request ? longest : confirmed ? p : old_p;
        logic [23:0] measured;
        wire [23:0] elapsed=sampled ? measured : prefix;
        // Rate takes effect at the next valid PIPE slot (at most 16 ns).
        // Permission to switch clocks may arrive arbitrarily later.
        wire visible=requested || clock_request || rate_set || elapsed>=64;
        wire [2:0] target=visible ? code : old_code;

        pcie_ltssm #(.LANES(2),.PIPE_WIDTH(W)) dut(
            .clk,.rst_n(1'b1),.enable(1'b1),.gen,.pclk_rate({2'b0,applied}),.target_pclk({2'b0,target}),.clock_request,
            .at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready,.state,.tx_enable,.target_speed(gen),
            .retrain('0),.link_disable('0),.hot_reset('0),.dl_active('1),.recovery_req('0),
            .received_dllp('0),.disable_bypass('0),.auto_speed_disable('0),
            .extended_sync('0),.force_eq('0),.select_deemphasis('0),.enter_compliance('0),
            .modified_compliance('0),.compliance_sos('0),.compliance_preset('0),.tx_margin('0),
            .loop_end('0),.pm_rx_pending(1'b0),.framing_error(1'b0),
            .enter_sleep('0),.enter_l2('0),.wake_link('0),.detect_done('0),
            .detected('0),.rx_elec_idle('0),.rx_valid('0),.os_valid('0),.inverted('0),
            .ts2('0),.link_pad('0),.lane_pad('0),.disable_pair('0),.os_kind('0),.os_tail('0),
            .run('0),.idles('0),.last_ts('0),.set_start(1'b0),.finished('0),.stream_paused('0),
            .packet_start('0),.sent('0),.eq_accepted('0),.setting_error('0));

        // RC_WAIT takes at least one old PCLK. The TxDataValid slot for
        // idle can trail that by up to one word or a header gap (pipe.sv).
        wire [6:0] native_p=(7'd16<<i)>>(old_gen-1);
        wire gap=old_gen>=3 && final_beat==63;
        wire [6:0] lead=(gap ? 2*native_p : native_p)-old_p;
        wire [27:0] lower={dut.ticks,dut.prescale};
        wire [23:0] upper=dut.quiet;
        wire [23:0] minimum=dut.failed ? 24384 : 3264;
        wire valid=legal(W,old_gen,old_code) && legal(W,gen,code) &&
                   (gen!=old_gen || code==old_code);
        // Start at real entry, or after an arbitrary whole number of
        // old-clock intervals before the request, to reach long deadlines.
        wire enter=state==RC_WAIT && dut.next==RC_SPEED;
        wire cut=!sampled && state==RC_SPEED && prefix+longest<=MAX_IDLE &&
                 (prefix & (old_p-1))==0 && lower==prefix && upper==prefix;
        logic tracking=0;
        wire observe=valid && (tracking || cut);
        wire launch=dut.next==RC_LOCK;
        wire stay=dut.next==RC_SPEED;
        // Two periods cover the move to RcvrLock and first sampled TX.
        wire [23:0] first=elapsed+period+p;
        wire [6:0] reserve=confirmed ? p : visible ? longest : old_p;
        wire [23:0] latest=upper+2*reserve;
        logic busy_before=0, busy_after=0;
        logic [2:0] lag=0;
        always_ff @(posedge clk) begin
            tracking<=enter || (observe && stay);
            measured<=observe ? elapsed+period : 0;
            requested<=observe && (requested || clock_request);
            changed<=observe && (changed || change);
            confirmed<=observe && (confirmed || ack);
            busy_before<=observe && (busy_before || (!clock_request && !confirmed && phy_busy));
            busy_after<=observe && (busy_after || (confirmed && phy_busy));
            lag<=!observe ? 0 : clock_request ? {lag[1:0],changed} : lag;
            if (sampled && $past(enter))
                assert(state==RC_SPEED && lower==0 && upper==0);
            if (sampled && $past(observe && stay)) begin
                assert(state==RC_SPEED && lower==$past(lower+low) && upper==$past(upper+high));
                assert(dut.failed==$past(dut.failed));
            end
            if (sampled && $past(observe && launch))
                assert(state==RC_LOCK && tx_enable==$past(dut.active));
            if (sampled && $past(observe && dut.next==DET_QUIET))
                assert(state==DET_QUIET && !tx_enable);
        end
        always_comb if (observe) begin
            assert(state==RC_SPEED && !tx_enable && lead+old_p<=64);
            assert((!confirmed || changed) && (!changed || requested));
            assert(lower<=elapsed && elapsed<=upper);
            if (!requested) assert(lower==upper);
            // Even a first grant at the next edge may lengthen it.
            assert(upper+(confirmed ? p : longest)<=MAX_IDLE);
            if (launch) begin
                assert(pipe_ready && first>=minimum+lead && first<=MAX_IDLE);
                assert(latest<=MAX_IDLE && lower>=minimum+64);
            end else if (stay) begin
                assert(latest<=MAX_IDLE && (!pipe_ready || lower<minimum+64));
            end else assert(dut.next==DET_QUIET && latest>MAX_IDLE && elapsed+period<=MAX_IDLE);
            cover(tracking && elapsed==0 && !clock_request && !pipe_ready);
            cover(change && ack && stay && p<old_p);
            cover(!clock_request && !confirmed && dut.next==DET_QUIET && upper+2*old_p<=MAX_IDLE);
            cover(ack && lag[2] && p>old_p && dut.next==DET_QUIET);
            cover(clock_request && !ack && lag[2] && p<old_p && dut.next==DET_QUIET);
            cover(launch && lag[2] && busy_before && busy_after && old_gen<gen && p<old_p && !dut.failed);
            cover(launch && lag[2] && busy_before && busy_after && old_gen>gen && p>old_p && dut.failed);
            cover(launch && gap && p==old_p && lower==minimum+64);
            cover(launch && lag[2] && p>old_p && latest==MAX_IDLE);
            cover(pipe_ready && lag[2] && p>old_p && dut.next==DET_QUIET);
        end
    end
endmodule
