// Base 5.0 4.2.6.7.2. A local transition proof with arbitrary initial
// LTSSM state and timer. Actual entry through training is checked on PIPE.
module proof_l1 (
    input logic clk, rst_n, enable, wake_link, retrain, hot_reset, link_disable, pipe_ready, rx_elec_idle,
    input logic [2:0] gen, rate
);
    import pcie_pkg::*;
    localparam logic [28:0] LIMIT=400000000; // 100 ms in quarter nanoseconds
    for (genvar armed=0;armed<=1;armed++) begin : port
        wire [5:0] state;
        wire active;
        pcie_ltssm #(.LANES(1),.L1_100MS_TIMEOUT(armed==1)) dut(
            .clk,.rst_n,.enable,.wake_link,.retrain,.hot_reset,.link_disable,.pipe_ready,
            .pclk_rate({2'b0,rate}),.gen,.rx_elec_idle,.active,.state,
            .target_speed(gen),.dl_active(1'b1),.recovery_req('0),.received_dllp('0),
            .disable_bypass('0),.auto_speed_disable('0),.extended_sync('0),.force_eq('0),
            .select_deemphasis('0),.enter_compliance('0),.modified_compliance('0),.compliance_sos('0),
            .compliance_preset('0),.tx_margin('0),.loop_end('0),.enter_sleep('0),.enter_l2('0),
            .detect_done('0),.detected('0),.rx_valid('0),.os_valid('0),.inverted('0),.ts2('0),
            .link_pad('0),.lane_pad('0),.disable_pair('0),.os_kind('0),.os_tail('0),.run('0),
            .idles('0),.last_ts('0),.finished('0),.stream_paused('0),.packet_start('0),
            .sent('0),.eq_accepted('0),.setting_error('0));
        wire [28:0] age={23'(dut.ticks),dut.prescale};
        wire directed=wake_link || retrain || hot_reset || link_disable || (active && !rx_elec_idle);
        wire timeout=armed && gen>=3 && age>=LIMIT;
        // 48 ns is the chosen directed wake guard (three 16 ns ticks).
        wire leave=pipe_ready && (gen==1 || age>=192) && (directed || timeout);
        logic on_deadline;
        logic check=0, idle;
        logic [5:0] expected;
        logic [28:0] after_tick;
        always_ff @(posedge clk) begin
            check<=rst_n && rate<=6 && gen>=1 && gen<=5;
            idle<=state==L1_IDLE;
            on_deadline<=age==LIMIT && gen>=3 && !directed;
            expected<=!enable ? DET_QUIET : leave ? RC_LOCK : L1_IDLE;
            after_tick<=age>=LIMIT ? LIMIT : age+(29'd64>>rate);
        end
        always_comb if (check && rst_n) begin
            if (idle) assert(state==expected);
            if (state==L1_IDLE) begin
                if (!idle) assert(age==0);
                else if (armed) begin
                    if (after_tick>=LIMIT) assert(age>=LIMIT);
                    else assert(age==after_tick);
                end
            end
            if (armed) begin
                cover(idle && state==L1_IDLE && age>=399999936 && age<LIMIT);
                cover(idle && state==L1_IDLE && age==LIMIT && !pipe_ready);
                cover(idle && state==RC_LOCK && on_deadline);
            end else cover(idle && state==L1_IDLE && age>=268435392);
        end
    end
endmodule
