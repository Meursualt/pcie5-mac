// Base 5.0 section 4.2.6.4.3. Local transition proof from arbitrary
// timer states, in quarter ns. Width and both clock choices are free.
module proof_speed_window (
    input logic clk, pipe_ready,
    input logic [2:0] old_gen, gen, old_code, code,
    input logic [5:0] final_beat
);
    import pcie_pkg::*;
    // PIPE 5.1 Table 3-1. Code 0 is 62.5 MHz, code 6 is 4 GHz.
    function automatic bit legal(input int w, input logic [2:0] g,c);
        if (g<1 || g>5) return 0;
        if (w==8) return c>=g+1 && c<=6;
        if (w==16) return c>=g && c<=(g<=2 ? 3 : g==3 ? 4 : g);
        return c==g-1 || (g<=2 && c==2) || (g==3 && c==3);
    endfunction

    localparam int MAX_IDLE=4000000;
    wire [6:0] old_p=7'd64>>old_code, p=7'd64>>code;
    // The single clock interval containing the switch can have any
    // length between these endpoints. The timer charged old_p for it.
    wire [6:0] shortest=old_p<p ? old_p : p, longest=old_p>p ? old_p : p;
    logic sampled=0;
    always_ff @(posedge clk) sampled<=1;
    for (genvar i=0;i<3;i++) begin : width
        localparam int W=8<<i;
        wire [5:0] state;
        wire [1:0] tx_enable;
        pcie_ltssm #(.LANES(2),.PIPE_WIDTH(W)) dut(
            .clk,.rst_n(1'b1),.enable(1'b1),.gen,.pclk_rate({2'b0,code}),
            .pipe_ready,.state,.tx_enable,.target_speed(gen),
            .retrain('0),.link_disable('0),.hot_reset('0),.dl_active('1),.recovery_req('0),
            .received_dllp('0),.disable_bypass('0),.auto_speed_disable('0),
            .extended_sync('0),.force_eq('0),.select_deemphasis('0),.enter_compliance('0),
            .modified_compliance('0),.compliance_sos('0),.compliance_preset('0),.tx_margin('0),
            .loop_end('0),.enter_sleep('0),.enter_l2('0),.wake_link('0),.detect_done('0),
            .detected('0),.rx_elec_idle('0),.rx_valid('0),.os_valid('0),.inverted('0),
            .ts2('0),.link_pad('0),.lane_pad('0),.disable_pair('0),.os_kind('0),.os_tail('0),
            .run('0),.idles('0),.last_ts('0),.finished('0),.stream_paused('0),
            .packet_start('0),.sent('0),.eq_accepted('0),.setting_error('0));

        // RC_WAIT uses at least one PCLK. If RX is already idle, the
        // timer can lead TX idle by the rest of one data slot, or two
        // slots at the 128b/130b header gap (formal/pipe.sv).
        wire [6:0] native_p=(7'd16<<i)>>(old_gen-1);
        wire gap=old_gen>=3 && final_beat==63;
        wire [6:0] lead=(gap ? 2*native_p : native_p)-old_p;
        wire [28:0] age=29'({dut.ticks,dut.prescale});
        wire [28:0] minimum=dut.failed ? 24000 : 3200;
        // From the last accumulated interval, allow the edge entering
        // RcvrLock and the edge sampling the first valid TX word.
        wire [28:0] first=age+2*p;
        wire [28:0] earliest=first+shortest;
        wire [28:0] latest=first+longest;
        // Rate may already indicate the destination while timer_pclk
        // is still the source frequency pending the clock handshake.
        wire pending=!pipe_ready && code==old_code && gen>=1 && gen<=5;
        wire valid=legal(W,old_gen,old_code) &&
            (pending || (legal(W,gen,code) && (gen!=old_gen || code==old_code)));
        wire timing=valid && state==RC_SPEED && dut.entry_period==old_p && age<=MAX_IDLE;
        wire launch=dut.next==RC_LOCK;
        always_comb if (timing) begin
            assert(lead+old_p<=64 && !tx_enable);
            cover(pending && !legal(W,gen,code) && dut.next==RC_SPEED);
            if (launch) begin
                assert(pipe_ready && earliest>=minimum+old_p+lead);
                assert(latest<=MAX_IDLE+old_p);
            end
            if (latest>MAX_IDLE+old_p) assert(dut.next==DET_QUIET);
            else if (pipe_ready && age>=minimum+64) assert(launch);
            else assert(dut.next==RC_SPEED && age+p<=MAX_IDLE);
            cover(launch && old_gen<gen && p<old_p && age==minimum+64);
            cover(launch && old_gen>gen && p>old_p && latest==MAX_IDLE+old_p);
            cover(launch && gap && p==old_p && dut.failed);
            cover(pipe_ready && dut.next==DET_QUIET && latest==MAX_IDLE+old_p+1);
        end
        // Check the cut points against the actual state and counter updates.
        always_ff @(posedge clk) if (sampled) begin
            if ($past(state==RC_WAIT && dut.next==RC_SPEED && code<=6))
                assert(state==RC_SPEED && age==0 && dut.entry_period==$past(p));
            if ($past(timing && dut.next==RC_SPEED))
                assert(state==RC_SPEED && age==$past(age+p) && dut.entry_period==$past(old_p));
            if ($past(timing && launch)) assert(state==RC_LOCK && tx_enable==$past(dut.active));
            cover($past(state==RC_WAIT) && timing);
        end
    end
endmodule
