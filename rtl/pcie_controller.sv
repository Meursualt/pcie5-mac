// Single-function PCIe controller. Common PCLK (clk) is an input to both
// sides of Original PIPE. Each lane has its own low-pin-count message bus.
module pcie_controller #(
    parameter bit ROOT_PORT=0, REQUEST_PRECODE=0,
    parameter int LANES=4, MAX_GEN=5, MAX_PAYLOAD=128, BAR0_BYTES=4096,
    parameter int TAGS=8, CPL_DEPTH=64,
    parameter logic [15:0] VENDOR_ID=16'h1234, DEVICE_ID=16'h0005, ROOT_ID=0,
    parameter logic [23:0] CLASS_CODE=24'hff0000,
    parameter int PIPE_WIDTH=32, PCLK_MIN_KHZ=62500, RETRY_DEPTH=16, RX_DEPTH=8,
    parameter int PCLK_GEN1_KHZ=0, PCLK_GEN2_KHZ=0, PCLK_GEN3_KHZ=0, PCLK_GEN4_KHZ=0,
    parameter bit HANDSHAKE_ALL_RATES=0, DYNAMIC_PRESETS=0,
    parameter logic [7:0] MIN_FOM=1,
    parameter logic [3*LANES-1:0] GEN3_RX_HINTS='0,
    parameter int EQ_ROUND_TRIP_NS=500,
    parameter int GEN4_TIME_STEPS=32, GEN4_TIME_RANGE=20, GEN4_VOLT_STEPS=32, GEN4_VOLT_RANGE=5,
    parameter int GEN5_TIME_STEPS=32, GEN5_TIME_RANGE=20, GEN5_VOLT_STEPS=32, GEN5_VOLT_RANGE=5,
    parameter bit L1_100MS_TIMEOUT=0, ASYNC_DETECT=0,
    localparam int W=MAX_PAYLOAD*8, TLP_W=W+160, D=LANES*PIPE_WIDTH
) (
    input  logic clk, rst_n, enable, wake,
    input  logic [LANES-1:0] phy_status, rx_valid, rx_data_valid, rx_start_block, rx_elec_idle,
    input  logic [LANES-1:0] pclk_change_ok,
    input  logic clock_switched,
    output logic clock_request, pclk_stop_ok, pclk_wake_req,
    output logic [LANES-1:0] pclk_change_ack,
    input  logic [LANES*2-1:0] rx_header,
    input  logic [LANES*3-1:0] rx_status,
    input  logic [D-1:0] rx_data,
    input  logic [D/8-1:0] rx_k,
    output logic [D-1:0] tx_data,
    output logic [D/8-1:0] tx_k,
    output logic [LANES*2-1:0] tx_header,
    output logic [LANES-1:0] tx_detect_rx, tx_elec_idle, rx_standby, rx_termination,
    output logic [LANES-1:0] tx_data_valid, tx_start_block, tx_compliance,
    output logic [3:0] rate, power_down,
    output logic [1:0] width,
    output logic [4:0] pclk_rate,
    output logic [8*LANES-1:0] m2p,
    input  logic [8*LANES-1:0] p2m,
    output logic [5:0] state,
    output logic [2:0] gen,
    output logic [4:0] link_width,
    output logic link_up, in_l0, dl_up, dl_active, reversed, transactions_pending, d3hot,
    input  logic csr_write,
    input  logic [11:0] csr_addr,
    input  logic [3:0] csr_be,
    input  logic [31:0] csr_wdata,
    output logic [31:0] csr_rdata,
    input  logic req_valid,
    input  logic [2:0] req_op,
    input  logic [63:0] req_addr,
    input  logic [15:0] req_target, req_cookie,
    input  logic [10:0] req_len,
    input  logic [3:0] req_first_be, req_last_be,
    input  logic [W-1:0] req_data,
    output logic req_ready, req_error,
    output logic rsp_valid,
    input  logic rsp_ready,
    output logic [15:0] rsp_cookie,
    output logic [2:0] rsp_status,
    output logic [10:0] rsp_len,
    output logic [12:0] rsp_byte_count,
    output logic [6:0] rsp_lower,
    output logic rsp_last, rsp_poisoned,
    output logic [W-1:0] rsp_data,
    // Posted writes must pass a stalled Non-Posted target (Base 5.0 Table 2-40).
    output logic mem_p_valid,
    input  logic mem_p_ready,
    output logic [63:0] mem_p_addr,
    output logic [10:0] mem_p_len,
    output logic [3:0] mem_p_first_be, mem_p_last_be,
    output logic [W-1:0] mem_p_data,
    output logic mem_np_valid, mem_np_write, mem_np_io,
    input  logic mem_np_ready,
    output logic [63:0] mem_np_addr,
    output logic [10:0] mem_np_len,
    output logic [3:0] mem_np_first_be, mem_np_last_be,
    output logic [31:0] mem_np_wdata,
    input  logic mem_rsp_valid, mem_abort,
    output logic mem_rsp_ready,
    input  logic [W-1:0] mem_rdata,
    input  logic irq_valid,
    output logic irq_ready, root_irq, system_error,
    output logic root_msi_write,
    output logic [63:0] root_msi_address,
    output logic [31:0] root_msi_data,
    output logic [3:0] intx,
    input  logic turn_off,
    output logic turn_off_ack,
    output logic [15:0] bdf,
    output logic [63:0] bar0,
    output logic [3:0] errors
);
    import pcie_pkg::*;
    wire [LANES-1:0] eval_req, eval_reject, eval_done, eval_good, rx_polarity, block_align_control;
    wire [LANES-1:0] phy_lane_error, mixed_data, parity_error, rx_margin_valid;
    wire expect_os;
    // After EDS a mixed block already triggers a deskew error. Record
    // which physical lanes received data (Base 5.0, 4.2.2.3.3).
    wire [LANES-1:0] lane_error=phy_lane_error | (expect_os ? mixed_data : '0);
    wire [LANES-1:0] framing_lane;
    wire [LANES-1:0] first_parity_error, second_parity_error;
    wire [18*LANES-1:0] tx_deemph;
    wire [12*LANES-1:0] peer_limits, local_limits;
    wire [198*LANES-1:0] preset_taps;
    wire [LANES-1:0] presets_ready;
    wire rate_ready;
    wire [15*LANES-1:0] trained_presets;
    wire [15*LANES-1:0] tx_margin_cmd, rx_margin_cmd;
    wire [16*LANES-1:0] margin_control, margin_status;
    wire [D-1:0] data_in, data_out;
    wire [D/8-1:0] k_in, k_out;
    wire [3:0] block_offset, compliance_preset;
    wire [2:0] target_speed, tx_margin, drive_margin, mps;
    wire [11:0] eq_status;
    wire [2:0] eq_event;
    wire [1:0] enhanced_rx, bw_event;
    wire gen2_deemphasis;
    wire [1:0] retimers;
    wire [22:0] remote_features;
    wire retrain, link_disable, bridge_reset, extended_sync, force_eq, disable_bypass;
    wire enter_compliance, modified_compliance, compliance_sos, select_deemphasis, auto_speed_disable;
    wire recovery_req, stream_paused, pause_req, tx_take, symbol_step, capture_data;
    wire data_valid, block_start, os_boundary, rx_error, stream_error, tx_precode;
    wire feature_valid, outstanding, have_fc, pm_valid, got_eios, turn_off_seen;
    wire rx_pm_l1, rx_pm_l23, rx_pm_ack, rx_pm_aspm, aspm_reject;
    wire hold_dllp, received_dllp;
    wire enter_sleep, enter_l2, block_tlp, ack_only;
    wire [7:0] pm_type;
    wire [2:0] tx_valid, tx_ready, rx_tlp_valid, rx_ready;
    wire rx_np_upstream, old_post, posted_full;
    // A disconnected RP needs room for one Posted TLP before FC_INIT1.
    // Direct Disabled through the PHY only (4.2.6.3.1.1, 4.2.6.9).
    wire phy_disable=link_disable || (!link_up && posted_full);
    wire [$clog2(CPL_DEPTH):0] rx_cpl_level;
    wire [$clog2(RX_DEPTH):0] rx_cpl_prior;
    wire [pcie_tlp_pkg::POST_CFG_W-1:0] posted_cfg, rx_posted_cfg;
    wire [41:0] io_cfg;
    wire [2:1] rx_oversize;
    wire [TLP_W*3-1:0] tx_tlp, rx_tlp;
    wire [32:0] tx_dwords, rx_dwords;
    wire bad_tlp, bad_dllp, replay_timeout, replay_rollover, protocol_error;
    wire fc_error, overflow, framing_error, malformed_tlp;
    // Bit 1 identifies errors caused by a received TLP (5.3.1.4.1).
    wire [1:0] correctable={bad_tlp,bad_dllp || replay_timeout || replay_rollover || framing_error || rx_error};
    wire [1:0] fatal_error={overflow || malformed_tlp,protocol_error || fc_error};
    wire tl_pending=|tx_valid;
    wire in_recovery=state==RC_EXIT || (state>=RC_LOCK && state<=EQ3);
    wire [LANES-1:0] active, l2_listen;
    (* async_reg="true" *) logic wake_meta, wake_sync;
    // The always-on clock manager must see a beacon while PCLK is off.
    // Only the synchronized copy is used by the LTSSM after restart.
    assign pclk_wake_req=power_down==3 && (wake || !enable || |(~rx_elec_idle & l2_listen));
    wire wake_link=wake_sync || (state==L1_IDLE && (req_valid || tl_pending || irq_valid || turn_off));

    wire [4:0] timer_pclk;
    wire tick_us, cpl_tick_us;
    pcie_tick timer(.clk,.rst_n,.clock_request,.timer_pclk,.pclk_rate,.tick_us,.cpl_tick_us);
    (* async_reg="true" *) logic [LANES-1:0] idle_meta, idle_sync;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin idle_meta<='1; idle_sync<='1; wake_meta<=0; wake_sync<=0; end
        else begin
            wake_meta<=wake;
            wake_sync<=wake_meta;
            idle_meta<=rx_elec_idle;
            idle_sync<=idle_meta;
        end
    end

    pcie_phy #(.LANES(LANES),.PIPE_WIDTH(PIPE_WIDTH),.MAX_GEN(MAX_GEN),
        .EQ_ROUND_TRIP_NS(EQ_ROUND_TRIP_NS),.GEN3_RX_HINTS(GEN3_RX_HINTS),.DYNAMIC_PRESETS(DYNAMIC_PRESETS),
        .PCLK_GEN1_KHZ(PCLK_GEN1_KHZ),.PCLK_GEN2_KHZ(PCLK_GEN2_KHZ),
        .PCLK_GEN3_KHZ(PCLK_GEN3_KHZ),.PCLK_GEN4_KHZ(PCLK_GEN4_KHZ),
        .HANDSHAKE_ALL_RATES(HANDSHAKE_ALL_RATES),.L1_100MS_TIMEOUT(L1_100MS_TIMEOUT),.ASYNC_DETECT(ASYNC_DETECT),
        .PCLK_MIN_KHZ(PCLK_MIN_KHZ),.ROOT_PORT(ROOT_PORT),.REQUEST_PRECODE(REQUEST_PRECODE)) phy(
        .*,.link_disable(phy_disable),.lane_error(phy_lane_error),.rx_elec_idle(idle_sync),.hot_reset(bridge_reset),.tx_last(),.eq_done());

    for (genvar i=0;i<LANES;i++) begin : lane
        wire [11:0] command;
        wire [1:0] result;
        wire [6:0] samples;
        wire [5:0] error_count;
        wire clear_done, margin_idle;
        // PIPE 5.1 sections 8.15.3 and 8.15.3.1. Issue one reset for
        // the affected lane. The PHY's reset response arrives in Recovery.
        wire [2:0] status=rx_status[3*i+:3];
        wire buffer_fault=in_l0 && active[i] && rx_valid[i] && rx_data_valid[i] &&
                          (gen!=1 || !idle_sync[i]) && (status==3'b101 || status==3'b110);
        pcie_pipe_bus #(.DYNAMIC_PRESETS(DYNAMIC_PRESETS),.MIN_FOM(MIN_FOM)) bus(
            .tx_eq_phase(ROOT_PORT ? state==EQ2 : state==EQ3),
            .gen,.rate_ready,.pclk_rate(timer_pclk),.presets_ready(presets_ready[i]),
            .preset_taps(preset_taps[198*i+:198]),.local_limits(local_limits[12*i+:12]),
            .clk,.rst_n,.phy_status(phy_status[i]),.m2p(m2p[8*i+:8]),.p2m(p2m[8*i+:8]),
            .polarity(rx_polarity[i]),.align_blocks(block_align_control[i]),
            .eval_req(eval_req[i]),.eval_reject(eval_reject[i]),.eval_phase(ROOT_PORT ? state==EQ3 : state==EQ2),
            .eval_done(eval_done[i]),.eval_good(eval_good[i]),.tx_margin(drive_margin),
            .deemph(tx_deemph[18*i+:18]),.peer_limits(peer_limits[12*i+:12]),
            .margin_control(command),.margin_status(result),.samples,.errors(error_count),
            .clear_done,.margin_idle,.elastic_reset(buffer_fault));
        if (MAX_GEN>=4) begin : lmr
            pcie_margin #(.ROOT_PORT(ROOT_PORT),.LANES(LANES),
                .GEN4_TIME_STEPS(GEN4_TIME_STEPS),.GEN4_TIME_RANGE(GEN4_TIME_RANGE),
                .GEN4_VOLT_STEPS(GEN4_VOLT_STEPS),.GEN4_VOLT_RANGE(GEN4_VOLT_RANGE),
                .GEN5_TIME_STEPS(GEN5_TIME_STEPS),.GEN5_TIME_RANGE(GEN5_TIME_RANGE),
                .GEN5_VOLT_STEPS(GEN5_VOLT_STEPS),.GEN5_VOLT_RANGE(GEN5_VOLT_RANGE)) margin(
                .clk,.rst_n,.tick_us,.dl_active,.in_l0,.in_recovery,.retimer(|retimers),.gen,
                .control(margin_control[16*i+:16]),.status(margin_status[16*i+:16]),
                .rx_valid(rx_margin_valid[i]),.rx_cmd(rx_margin_cmd[15*i+:15]),
                .tx_cmd(tx_margin_cmd[15*i+:15]),.phy_control(command),.phy_status(result),
                .clear_done,.margin_idle,.samples,.errors(error_count));
        end else begin : no_lmr
            assign command=0;
            assign margin_status[16*i+:16]=0;
            assign tx_margin_cmd[15*i+:15]=0;
        end
    end
    pcie_dl #(.LANES(LANES),.PIPE_WIDTH(PIPE_WIDTH),.MAX_PAYLOAD(MAX_PAYLOAD),
        .RETRY_DEPTH(RETRY_DEPTH),.RX_DEPTH(RX_DEPTH),.CPL_DEPTH(CPL_DEPTH),
        .POST_CFG_W(pcie_tlp_pkg::POST_CFG_W),.ROOT_PORT(ROOT_PORT)) dl(
        .*,.tx_hold(hold_dllp || enter_sleep),.pclk_rate(timer_pclk),.feature_enable(1'b1),
        .tx_data(data_in),.tx_k(k_in),
        .rx_valid(data_valid),.rx_error(stream_error),.rx_data(data_out),.rx_k(k_out),.scaled(),.pm_ready());
    pcie_pm #(.ROOT_PORT(ROOT_PORT)) pm(.*,.pclk_rate(timer_pclk),
        .tl_pending(turn_off_seen ? tl_pending : tx_valid[2]),
        .reply_ready(tx_ready[0]),.idle_reached(state==L1_ENTRY || state==L2_IDLE));
    pcie_tl #(.ROOT_PORT(ROOT_PORT),.REQUEST_PRECODE(REQUEST_PRECODE),.LANES(LANES),
        .MAX_GEN(MAX_GEN),.MAX_PAYLOAD(MAX_PAYLOAD),.BAR0_BYTES(BAR0_BYTES),
        .TAGS(TAGS),.CPL_DEPTH(CPL_DEPTH),.RX_DEPTH(RX_DEPTH),.VENDOR_ID(VENDOR_ID),.DEVICE_ID(DEVICE_ID),
        .ROOT_ID(ROOT_ID),.CLASS_CODE(CLASS_CODE)) tl(.*);
endmodule

// PCLK handover can precede its acknowledgement. Configuration timers
// credit only the shorter possible period. For a non-configuration request
// count half the longer one, bounding the nominal 20 ms timeout to 40 ms
// even through repeated handovers (Base 5.0 Table 7-32).
module pcie_tick(
    input logic clk, rst_n, clock_request,
    input logic [4:0] timer_pclk, pclk_rate,
    output wire tick_us, cpl_tick_us
);
    wire switching=clock_request && timer_pclk!=pclk_rate;
    wire accelerate=timer_pclk<pclk_rate;
    wire [4:0] slower=accelerate ? timer_pclk : pclk_rate;
    wire [4:0] faster=accelerate ? pclk_rate : timer_pclk;
    wire [1:0] pulse;
    assign {cpl_tick_us,tick_us}=pulse;
    for (genvar i=0;i<2;i++) begin : us
        wire [4:0] code=switching ? (i==1 ? slower+1'b1 : faster) : timer_pclk;
        logic [11:0] fraction;
        wire [11:0] elapsed=fraction+(12'd64>>code);
        assign pulse[i]=elapsed>=4000;
        always_ff @(posedge clk or negedge rst_n)
            if (!rst_n) fraction<=0;
            else fraction<=pulse[i] ? elapsed-12'd4000 : elapsed;
    end
endmodule
