// Base 5.0 4.2.6.7.2, 4.2.6.8.1. A local transition proof with arbitrary initial
// LTSSM state and timer. Actual entry through training is checked on PIPE.
module proof_l1 (
    input logic clk, rst_n, enable, wake_link, retrain, hot_reset, link_disable, pipe_ready,
    input logic [1:0] rx_elec_idle,
    input logic [2:0] gen, rate
);
    import pcie_pkg::*;
    localparam logic [28:0] LIMIT=406400000; // Guarded 101.6 ms in quarter nanoseconds
    for (genvar i=0;i<4;i++) begin : port
        localparam bit ROOT=i>=2, ARMED=(i%2)==1;
        wire [5:0] state;
        wire [1:0] active;
        wire pclk_stop_ok;
        pcie_ltssm #(.LANES(2),.ROOT_PORT(ROOT),.L1_100MS_TIMEOUT(ARMED)) dut(
            .clk,.rst_n,.enable,.wake_link,.retrain,.hot_reset,.link_disable,.at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready,
            .clock_request(1'b0),.target_pclk({2'b0,rate}),
            .pclk_rate({2'b0,rate}),.gen,.rx_elec_idle,.active,.state,.pclk_stop_ok,
            .target_speed(gen),.dl_active(1'b1),.recovery_req('0),.received_dllp('0),
            .disable_bypass('0),.auto_speed_disable('0),.extended_sync('0),.force_eq('0),
            .select_deemphasis('0),.enter_compliance('0),.modified_compliance('0),.compliance_sos('0),
            .compliance_preset('0),.tx_margin('0),.loop_end('0),.pm_rx_pending(1'b0),.framing_error(1'b0),
            .enter_sleep('0),.enter_l2('0),
            .detect_done('0),.detected('0),.rx_valid('0),.os_valid('0),.inverted('0),.ts2('0),
            .link_pad('0),.lane_pad('0),.disable_pair('0),.os_kind('0),.os_tail('0),.run('0),
            .idles('0),.last_ts('0),.set_start(1'b0),.finished('0),.stream_paused('0),.packet_start('0),
            .sent('0),.eq_accepted('0),.setting_error('0));
        wire [28:0] age={23'(dut.ticks),dut.prescale};
        // Sample the hardware history only at the cut point. Then keep
        // an independent record while the selected detector is armed.
        logic check=0, remembered, idle, deep, stopped, on_deadline, pulse;
        logic requested, local_pulse;
        logic [5:0] expected;
        logic [28:0] after_tick;
        wire held=check ? remembered : dut.exit_pending;
        wire saved=check ? requested : dut.local_pending;
        wire local_req=wake_link || saved;
        wire [1:0] listen=ROOT ? (active[0] ? 2'b01 : active) : 2'b11;
        wire l1=state==L1_IDLE, l2=state==L2_IDLE;
        wire listening=l1 || (l2 && age>=256);
        wire remote=listening && |((l1 ? active : listen) & ~rx_elec_idle);
        wire directed=local_req || retrain || hot_reset || link_disable;
        wire timeout=ARMED && gen>=3 && age>=LIMIT;
        // The chosen guards are 48 ns in L1 above Gen1 and 64 ns in L2.
        wire leave=pipe_ready && (gen==1 || age>=192) && (directed || timeout || remote || held);
        wire ready=pipe_ready && age>=256;
        wire detect=ready && (remote || held || (ROOT && local_req));
        wire beacon=ready && !ROOT && local_req;
        always_ff @(posedge clk) begin
            check<=rst_n && rate<=6 && gen>=1 && gen<=5;
            idle<=l1; deep<=l2;
            remembered<=listening && (remote || held);
            requested<=(l1 || l2) && local_req;
            pulse<=enable && remote && !held && !pipe_ready;
            local_pulse<=enable && (l1 || l2) && wake_link && !saved && !pipe_ready;
            stopped<=enable && l2 && ready && !detect && !beacon;
            on_deadline<=age==LIMIT && gen>=3 && !directed && !remote && !held;
            if (!enable) expected<=DET_QUIET;
            else if (l1) expected<=leave ? RC_LOCK : L1_IDLE;
            else expected<=detect ? DET_QUIET : beacon ? L2_WAKE : L2_IDLE;
            after_tick<=age>=LIMIT ? LIMIT : age+(29'd64>>rate);
        end
        always_comb if (check && rst_n) begin
            if (idle || deep) assert(state==expected);
            assert(pclk_stop_ok==stopped);
            assert(dut.exit_pending==((l1 || l2) && remembered));
            assert(dut.local_pending==((l1 || l2) && requested));
            cover(local_pulse && l1 && !wake_link && !remote && !held && !timeout &&
                  !retrain && !hot_reset && !link_disable && enable && leave);
            cover(local_pulse && l2 && !wake_link && !remote && !held && enable &&
                  (ROOT ? detect : beacon));
            if (!ROOT) cover(l2 && enable && saved && held && !wake_link && !remote && ready);
            cover(pulse && l1 && !remote && !directed && !timeout && enable && leave);
            cover(pulse && l2 && !remote && !local_req && enable && detect);
            if (state==L1_IDLE) begin
                if (!idle) assert(age==0);
                else if (ARMED) begin
                    if (after_tick>=LIMIT) assert(age>=LIMIT);
                    else assert(age==after_tick);
                end
            end
            if (ARMED) begin
                cover(idle && state==L1_IDLE && age>=LIMIT-64 && age<LIMIT);
                cover(idle && state==L1_IDLE && age==LIMIT && !pipe_ready);
                cover(idle && state==RC_LOCK && on_deadline);
            end else cover(idle && state==L1_IDLE && age>=268435392);
        end
    end
endmodule
