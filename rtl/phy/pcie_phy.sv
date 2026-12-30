// Link-side stream is in wire byte order, logical lane 0 first. PHY-side
// vectors are lane-major, low slices correspond to physical lane 0.
module pcie_phy #(
    parameter int LANES=4, PIPE_WIDTH=32, MAX_GEN=5, PCLK_MIN_KHZ=62500,
    parameter int PCLK_GEN1_KHZ=0, PCLK_GEN2_KHZ=0, PCLK_GEN3_KHZ=0, PCLK_GEN4_KHZ=0,
    parameter bit HANDSHAKE_ALL_RATES=0,
    parameter bit ROOT_PORT=0, REQUEST_PRECODE=0, DYNAMIC_PRESETS=0,
    parameter logic [7:0] LINK_NUMBER=0, N_FTS=32,
    parameter logic [3*LANES-1:0] GEN3_RX_HINTS='0,
    parameter int EQ_ROUND_TRIP_NS=500,
    parameter bit L1_100MS_TIMEOUT=0, ASYNC_DETECT=0
) (
    input  logic clk, rst_n, enable,
    input  logic [2:0] target_speed,
    input  logic retrain, link_disable, hot_reset, dl_active, recovery_req,
    input  logic received_dllp, framing_error,
    input  logic [LANES-1:0] framing_lane,
    output logic hold_dllp,
    input  logic disable_bypass, auto_speed_disable, extended_sync, force_eq, select_deemphasis,
    input  logic enter_compliance, modified_compliance, compliance_sos,
    input  logic [3:0] compliance_preset,
    input  logic [2:0] tx_margin,
    output logic [2:0] drive_margin,
    output logic [LANES-1:0] tx_compliance,
    input  logic enter_sleep, enter_l2, wake_link,
    output logic got_eios, pclk_stop_ok,
    output logic [LANES-1:0] active, l2_listen,
    input  logic [LANES-1:0] phy_status, rx_valid, rx_data_valid, rx_start_block, rx_elec_idle,
    input  logic [LANES-1:0] pclk_change_ok,
    input  logic clock_switched,
    output logic clock_request,
    output logic [LANES-1:0] pclk_change_ack,
    input  logic [LANES*2-1:0] rx_header,
    input  logic [LANES*3-1:0] rx_status,
    input  logic [LANES*PIPE_WIDTH-1:0] rx_data,
    input  logic [LANES*PIPE_WIDTH/8-1:0] rx_k,
    output logic [LANES*PIPE_WIDTH-1:0] tx_data,
    output logic [LANES*PIPE_WIDTH/8-1:0] tx_k,
    output logic [LANES*2-1:0] tx_header,
    output logic [LANES-1:0] tx_detect_rx, tx_elec_idle, rx_standby, rx_termination, rx_polarity,
    output logic [LANES-1:0] tx_data_valid, tx_start_block, block_align_control,
    output logic [3:0] rate, power_down,
    output logic [1:0] width,
    output logic [4:0] pclk_rate, timer_pclk,
    output logic [LANES*18-1:0] tx_deemph,
    output logic [LANES*12-1:0] peer_limits,
    output logic [LANES-1:0] eval_req, eval_reject,
    input  logic [LANES-1:0] eval_done, eval_good,
    output logic rate_ready,
    input  logic [LANES-1:0] presets_ready,
    input  logic [198*LANES-1:0] preset_taps,
    input  logic [12*LANES-1:0] local_limits,
    input  logic [LANES*15-1:0] tx_margin_cmd,
    output logic [LANES*15-1:0] rx_margin_cmd,
    output logic [LANES-1:0] rx_margin_valid, parity_error, lane_error, buffer_fault, mixed_data,
    output logic [LANES-1:0] first_parity_error, second_parity_error,
    input  logic [LANES*PIPE_WIDTH-1:0] data_in,
    input  logic [LANES*PIPE_WIDTH/8-1:0] k_in,
    input  logic stream_paused,
    output logic tx_take, tx_last, pause_req, symbol_step, capture_data,
    output logic [3:0] block_offset,
    output logic [LANES*PIPE_WIDTH-1:0] data_out,
    output logic [LANES*PIPE_WIDTH/8-1:0] k_out,
    output logic data_valid, block_start, os_boundary, rx_error, stream_error,
    output logic [5:0] state,
    output logic [2:0] gen, eq_done,
    output logic [11:0] eq_status,
    output logic [2:0] eq_event,
    output logic [1:0] enhanced_rx, bw_event,
    output logic gen2_deemphasis,
    output logic [1:0] retimers,
    output logic [LANES*15-1:0] trained_presets,
    output logic [4:0] link_width,
    output logic link_up, in_l0, reversed, tx_precode
);
    import pcie_pkg::*;
    localparam int B=PIPE_WIDTH/8;
    wire [2:0] target_gen, proposed_gen;
    wire [3:0] target_power, lane_base, request, sent;
    wire detect, detect_done, pipe_ready, tx_step, finished, stream_step;
    wire [LANES-1:0] detected, tx_enable, os_valid, inverted, ts2, disable_pair;
    wire [LANES-1:0] link_pad, lane_pad, pad_link, pad_lane, eq_accepted;
    wire [LANES*4-1:0] os_kind, os_tail, run;
    wire [3:0] idles;
    wire [LANES*80-1:0] last_ts;
    wire [LANES*3-1:0] seed_index;
    wire [LANES*31-1:0] eq;
    wire [LANES*4-1:0] test_preset;
    wire [LANES*8-1:0] pattern_status;
    wire [LANES-1:0] jitter;
    wire [LANES-1:0] loop_end, loop_noise, detect_pins, data_idle;
    wire [LANES-1:0] setting_error;
    wire [LANES-1:0] local_error;
    wire [LANES-1:0] symbol_lock;
    // RxValid may fall before synchronized RxElecIdle after a directed EIOS.
    wire lost_lock=!got_eios && |(active & ~symbol_lock & ~rx_elec_idle);
    wire pm_rx_pending, legacy_tail_pending, training_capture;
    // TS1 can close every lane on the cycle that the last partial
    // word enters deskew. Retain capture until it has retired.
    assign capture_data=training_capture || (state==RC_LOCK && link_up && legacy_tail_pending);
    logic recover_after_idle;
    always_ff @(posedge clk) begin
        if (!rst_n || in_l0 || state==RC_LOCK || state==DET_QUIET) recover_after_idle<=0;
        else if (gen>=3 && capture_data && (rx_error || recovery_req)) recover_after_idle<=1;
    end
    wire request_eq, preset_exchange, restore_eq, restart_eq;
    // Compliance and Loopback can override the negotiated Gen2 level.
    wire negotiated_deemphasis;
    wire [LANES-1:0] deemphasis;
    // Use the same first selected pin as the Loopback rate decision.
    assign gen2_deemphasis=|(deemphasis & (active & -active));
    wire [LANES*3-1:0] rx_preset_gen;
    // Keep loopback selected until TxElecIdle can be sampled (PIPE 5.1, 8.16).
    assign tx_detect_rx=(state==LB_ACTIVE || state==LB_EXIT) ? active & ~tx_elec_idle : detect_pins;
    wire modified, sos;
    wire [7:0] link_id, rates, control;
    wire [LANES*8-1:0] lane_id;
    wire force_exit, reset_interval, stop_stream, clear_runs, disable_scramble;
    // The Idle symbols following TS2 or SDS are already part of the
    // data stream. Keep the framer available for scheduled SKPs and EDS.
    wire idle_stream=(state==CFG_IDLE || state==RC_IDLE) && request==OS_DATA;
    wire in_stream=in_l0 || stop_stream || idle_stream;
    wire [LANES*B-1:0] packet_mark;
    for (genvar i=0;i<LANES*B;i++)
        assign packet_mark[i]=k_out[i] && (data_out[8*i+:8]==STP || data_out[8*i+:8]==SDP);
    assign gen=rate[2:0]+1'b1;
    assign symbol_step=tx_step;
    assign tx_take=stream_step && in_stream;

    pcie_pipe #(.LANES(LANES),.PIPE_WIDTH(PIPE_WIDTH),.PCLK_MIN_KHZ(PCLK_MIN_KHZ),
        .PCLK_GEN1_KHZ(PCLK_GEN1_KHZ),.PCLK_GEN2_KHZ(PCLK_GEN2_KHZ),
        .PCLK_GEN3_KHZ(PCLK_GEN3_KHZ),.PCLK_GEN4_KHZ(PCLK_GEN4_KHZ),
        .HANDSHAKE_ALL_RATES(HANDSHAKE_ALL_RATES)) pipe_ctl(
        .*,.tx_detect_rx(detect_pins),.tx_elec_idle(data_idle),.ready(rate_ready),.block_start());
    // A timed-out speed change can leave an old FIR write pending in Detect.
    // Power-only handshakes in L1 and L2 need no new static setting.
    wire wait_taps=state==RC_SPEED || state==DET_QUIET || state==POLL_CHANGE ||
                   state==POLL_RETURN || state==LB_CHANGE || (DYNAMIC_PRESETS && gen>=3);
    assign pipe_ready=rate_ready && (!wait_taps || &presets_ready);
    pcie_ltssm #(.LANES(LANES),.PIPE_WIDTH(PIPE_WIDTH),.MAX_GEN(MAX_GEN),
        .ROOT_PORT(ROOT_PORT),.LINK_NUMBER(LINK_NUMBER),.L1_100MS_TIMEOUT(L1_100MS_TIMEOUT),.ASYNC_DETECT(ASYNC_DETECT)) training(
        .*,.capture_data(training_capture),.gen2_deemphasis(negotiated_deemphasis),.set_start(tx_step && block_offset==0),
        .at_p1(power_down==2),.pclk_rate(timer_pclk),.target_pclk(pclk_rate),.packet_start(data_valid && |packet_mark),
        .recovery_req(|{recover_after_idle,recovery_req,rx_error,lost_lock}));

    for (genvar i=0;i<LANES;i++) begin : adapt
        // PIPE 5.1 8.10. The PHY generates Beacon in P2. Keep the
        // digital transmitter idle and select the negotiated Lane 0.
        assign tx_elec_idle[i]=data_idle[i] && !(state==L2_WAKE && active[i] && lane_id[i*8+:8]==0);
        if (LANES==1) assign lane_error[i]=local_error[i] || (active[i] && framing_lane[0]);
        else assign lane_error[i]=local_error[i] ||
            (active[i] && framing_lane[lane_id[8*i+:$clog2(LANES)]]);
        assign deemphasis[i]=tx_deemph[18*i];
        pcie_equalizer #(.ROOT_PORT(ROOT_PORT),.REQUEST_PRECODE(REQUEST_PRECODE),
            .ROUND_TRIP_NS(EQ_ROUND_TRIP_NS),
            .GEN3_RX_HINT(GEN3_RX_HINTS[3*i+:3]),.DYNAMIC_PRESETS(DYNAMIC_PRESETS)) tuner(
            .taps_ready(presets_ready[i]),.preset_taps(preset_taps[198*i+:198]),.local_limits(local_limits[12*i+:12]),
            .clk,.rst_n,.state,.gen,.proposed_gen,.preset_gen(rx_preset_gen[3*i+:3]),.active(active[i]),
            .select_deemphasis(negotiated_deemphasis),.test_preset(test_preset[4*i+:4]),
            .setting_error(setting_error[i]),.request_eq,.preset_exchange,.restore_eq,.restart_eq,
            .trained_presets(trained_presets[15*i+:15]),
            .pclk_rate(timer_pclk),.tx_precode,.ts(last_ts[80*i+:80]),.ts2(ts2[i]),.run(run[4*i+:4]),
            .tx_ts1(tx_step && block_offset==0 && sent==OS_TS1 && !tx_elec_idle[i]),
            .rx_ts1(os_valid[i] && os_kind[4*i+:4]==OS_TS1),
            .eval_done(eval_done[i]),.eval_good(eval_good[i]),.eval_req(eval_req[i]),
            .eval_reject(eval_reject[i]),
            .accepted(eq_accepted[i]),.deemph(tx_deemph[18*i+:18]),
            .peer_limits(peer_limits[12*i+:12]),.eq(eq[31*i+:31]));
    end

    logic [LANES*PIPE_WIDTH-1:0] striped;
    logic [LANES*B-1:0] striped_k;
    pcie_lane_map #(.LANES(LANES),.PIPE_WIDTH(PIPE_WIDTH)) stripe(
        .link_width(in_stream ? link_width : 5'd0),.lane_base,.reversed,
        .data_in,.k_in,.data_out(striped),.k_out(striped_k));
    pcie_phy_tx #(.LANES(LANES),.PIPE_WIDTH(PIPE_WIDTH)) transmit(
        .*, .step(tx_step), .idle(data_idle), .n_fts(N_FTS), .precode(tx_precode),
        .margin(tx_margin_cmd), .stream_data(striped), .stream_k(striped_k), .stream_last(tx_last));
    pcie_phy_rx #(.LANES(LANES),.PIPE_WIDTH(PIPE_WIDTH),.DETECT_RETIMERS(MAX_GEN>=4)) receive_path(
        .*, .precode(REQUEST_PRECODE && gen==5 && state!=POLL_COMPLIANCE),
        .lane_error(local_error),
        .check_pattern(state==POLL_COMPLIANCE && modified),.margin(rx_margin_cmd),
        .margin_valid(rx_margin_valid), .stream_valid(data_valid),
        .stream_data(data_out), .stream_k(k_out));
endmodule
