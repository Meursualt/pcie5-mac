module pcie_tl #(
    parameter bit ROOT_PORT=0, REQUEST_PRECODE=0,
    parameter int LANES=4, MAX_GEN=5, MAX_PAYLOAD=128, BAR0_BYTES=4096,
    parameter int TAGS=8, CPL_DEPTH=64, RX_DEPTH=8,
    parameter logic [15:0] VENDOR_ID=16'h1234, DEVICE_ID=16'h0005, ROOT_ID=0,
    parameter logic [23:0] CLASS_CODE=24'hff0000,
    localparam int W=MAX_PAYLOAD*8, TLP_W=W+160
) (
    input  logic clk, rst_n, tick_us, cpl_tick_us,
    input  logic link_up, dl_up, dl_active, outstanding, aspm_reject,
    input  logic [5:0] state,
    input  logic [2:0] gen,
    input  logic [4:0] link_width,
    input  logic tx_precode, feature_valid,
    input  logic [11:0] eq_status,
    input  logic [2:0] eq_event,
    input  logic [1:0] enhanced_rx, bw_event,
    input  logic gen2_deemphasis,
    input  logic [1:0] retimers,
    input  logic [22:0] remote_features,
    input  logic [LANES-1:0] lane_error, parity_error,
    input  logic [LANES-1:0] first_parity_error, second_parity_error,
    input  logic [LANES*15-1:0] trained_presets,
    input  logic [LANES*16-1:0] margin_status,
    output logic [LANES*16-1:0] margin_control,
    input  logic [1:0] correctable, fatal_error, // [1] received TLP, [0] other Link events
    output logic [2:0] target_speed, tx_margin, mps,
    output logic retrain, link_disable, bridge_reset, extended_sync, d3hot,
    output logic force_eq, disable_bypass, enter_compliance, modified_compliance, compliance_sos,
    output logic [3:0] compliance_preset,
    output logic select_deemphasis, auto_speed_disable, transactions_pending, turn_off_seen,
    output logic [2:0] tx_valid,
    input  logic [2:0] tx_ready,
    output logic [TLP_W*3-1:0] tx_tlp,
    output logic [32:0] tx_dwords,
    output logic [pcie_tlp_pkg::POST_CFG_W-1:0] posted_cfg,
    output logic [41:0] io_cfg,
    input  logic [pcie_tlp_pkg::POST_CFG_W-1:0] rx_posted_cfg,
    input  logic [2:1] rx_oversize,
    input  logic rx_np_upstream, old_post,
    input  logic [$clog2(CPL_DEPTH):0] rx_cpl_level,
    input  logic [$clog2(RX_DEPTH):0] rx_cpl_prior,
    input  logic [2:0] rx_tlp_valid,
    output logic [2:0] rx_ready,
    input  logic [3*TLP_W-1:0] rx_tlp,
    input  logic [32:0] rx_dwords,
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
    import pcie_tlp_pkg::*;
    wire [7:0] secondary_bus, subordinate_bus;
    wire [31:0] io_base, io_limit, mem_window, pref_window, pref_upper_base, pref_upper_limit;
    wire memory_enable, bus_master, io_enable, isa_enable, serr_enable, msi_enable, timeout_disable, rcb_128;
    wire [1:0] window_enable;
    wire [3:0] report_enable;
    wire [2:0] mrrs, next_mps;
    wire [63:0] msi_address;
    wire [15:0] msi_data;
    wire [9:0] slot_power;
    wire [1:0] rq_valid, rq_ready;
    wire [2*TLP_W-1:0] rq_tlp;
    wire [21:0] rq_len;
    wire wire_pending, unexpected_cpl, malformed_cpl, cpl_timeout;
    wire [1:0] unsupported, poison;
    wire malformed, aborted;
    wire message_valid, unsupported_msg, malformed_msg, silent_msg, send_msg;
    wire [159:0] message;
    wire [127:0] msg;
    wire [2:0] remote_errors;
    wire [15:0] pme_id;
    wire pme, legacy_irq, completer_busy, rq_can_take;
    // EP uses the first two RP window fields for its 64-bit BAR.
    // Decode queued Posted writes with the policy in force on arrival.
    assign posted_cfg=ROOT_PORT ? {mps,memory_enable,mem_window,pref_window,
                                  pref_upper_base,pref_upper_limit,bus_master} : {mps,memory_enable,bar0,65'b0};
    assign io_cfg={io_enable,isa_enable,io_base[31:12],io_limit[31:12]};
    wire stop_app=turn_off_seen || (ROOT_PORT && turn_off);
    assign req_ready=rq_can_take && !stop_app;
    wire [11:0] cfg_addr;
    wire [3:0] cfg_be;
    wire [31:0] cfg_wdata, cfg_rdata;
    wire [15:0] cfg_target;
    wire cfg_write;
    // PCI parity follows the received payload even when a request
    // check fails (7.5.1.1.4, 7.5.1.3.7).
    wire received_cpl=rx_tlp_valid[2] && rx_ready[2];
    wire got_cpl=received_cpl && !unexpected_cpl && !malformed_cpl;
    wire [2:0] cpl_status=rx_tlp[2*TLP_W+53+:3];
    wire received_ca=got_cpl && cpl_status==CA;
    wire received_ur=got_cpl && cpl_status!=SC && cpl_status!=CA && cpl_status!=CRS;
    wire posted_cfg_t saved=rx_posted_cfg;
    wire [2:0] oversize={rx_oversize,1'b0};
    wire [2:0] poisoned_rx;
    for (genvar q=0;q<3;q++) begin : parity
        wire [31:0] dw0=rx_tlp[q*TLP_W+:32];
        wire bad=q==0 || MAX_PAYLOAD==128 ?
            malformed_packet(dw0,rx_dwords[q*11+:11],q==0 ? saved.mps : mps) :
            packet_dw(dw0)!=rx_dwords[q*11+:11] || oversize[q];
        assign poisoned_rx[q]=rx_tlp_valid[q] && rx_ready[q] && dw0[6] && dw0[22] && !bad;
    end
    wire rx_poison_cpl=poisoned_rx[2];
    wire rx_poison=|poisoned_rx;
    // Base 5.0 Fig. 6-2. Without AER, advisory errors end before
    // Device Status and message generation. Keep independent packets
    // separate until after applying the precedence rules for each.
    wire posted_ur=unsupported[0] || unsupported_msg;
    // 2.7.2.2 and 6.2.3.2.4.1 n.90. Among NP requests with data,
    // Type[2] selects CfgWr and AtomicOps. Poison keeps UR non-advisory.
    wire ur=posted_ur || (unsupported[1] && poison[1] && rx_tlp[TLP_W+2]);
    // A discarded Type 1 VDM isolates the poisoned payload (6.2.3.2.4.3).
    wire poison_error=(poison[1] && !unsupported[1]) ||
                      (poison[0] && !posted_ur && !malformed_msg && !silent_msg);
    wire tlp_fatal=fatal_error[1] || malformed || malformed_msg || malformed_cpl;
    wire tlp_nonfatal=poison_error || (ur && (report_enable[3] || serr_enable));
    wire [2:0] report;
    assign errors={ur,tlp_fatal || fatal_error[0],cpl_timeout || poison_error || ur,|correctable};
    assign report[0]=errors[0] && report_enable[0];
    assign report[1]=(cpl_timeout || tlp_nonfatal) && (report_enable[1] || serr_enable);
    assign report[2]=errors[2] && (report_enable[2] || serr_enable);

    // Record status immediately. In D3hot only received TLP errors
    // initiate Messages. Merge saved events of the same severity.
    logic [2:0] deferred;
    wire [2:0] notify=d3hot ? report & {tlp_fatal,tlp_nonfatal,correctable[1]} : report | deferred;
    always_ff @(posedge clk)
        if (!rst_n || !dl_up) deferred<=0;
        else deferred<=(report | deferred) & ~notify;

    wire sent_serr=serr_enable && send_msg && tx_ready[0] &&
                   (msg[63:56]==8'h31 || msg[63:56]==8'h33);
    // Local Root Port MSI writes target the host interrupt fabric.
    // Forwarded INTx pins are independent of the port's own masking.
    assign root_irq=ROOT_PORT && (legacy_irq || |intx);
    assign root_msi_address=ROOT_PORT ? msi_address : 0;
    assign root_msi_data=ROOT_PORT ? {16'b0,msi_data} : 0;
    assign csr_rdata=ROOT_PORT ? cfg_rdata : 0;

    // Base 5.0 Table 4-20. Configuration can report a Receiver Error
    // before the physical link comes up and VC0 finishes initialization.
    wire configuring=state>=CFG_WIDTH_START && state<=CFG_IDLE;
    wire reset_config=!ROOT_PORT && !dl_up && !link_up && !configuring;
    pcie_config #(.ROOT_PORT(ROOT_PORT),.LANES(LANES),.MAX_GEN(MAX_GEN),
        .MAX_PAYLOAD(MAX_PAYLOAD),.BAR0_BYTES(BAR0_BYTES),.VENDOR_ID(VENDOR_ID),
        .DEVICE_ID(DEVICE_ID),.CLASS_CODE(CLASS_CODE),.ROOT_ID(ROOT_ID),
        .REQUEST_PRECODE(REQUEST_PRECODE)) registers(
        .*,.hot_reset(reset_config),.transactions_pending(wire_pending),
        .write(ROOT_PORT ? csr_write : cfg_write),.addr(ROOT_PORT ? csr_addr : cfg_addr),
        .be(ROOT_PORT ? csr_be : cfg_be),.wdata(ROOT_PORT ? csr_wdata : cfg_wdata),
        .target_id(cfg_target),.rdata(cfg_rdata),.signaled_ca(aborted));

    pcie_requester #(.ROOT_PORT(ROOT_PORT),.MAX_PAYLOAD(MAX_PAYLOAD),
        .TAGS(TAGS),.CPL_DEPTH(CPL_DEPTH),.RX_DEPTH(RX_DEPTH)) requester(
        .*,.req_valid(req_valid && !stop_app),.req_ready(rq_can_take),
        .memory_enable(window_enable[1]),.io_enable(window_enable[0]),
        .tx_valid(rq_valid),.tx_ready(rq_ready),.tx_tlp(rq_tlp),.tx_len(rq_len),
        .cpl_valid(rx_tlp_valid[2]),.cpl_ready(rx_ready[2]),.rx_post_pop(rx_tlp_valid[0] && rx_ready[0]),
        .cpl(rx_tlp[2*TLP_W+:TLP_W]),.cpl_len(rx_dwords[32:22]),.cpl_oversize(rx_oversize[2]));
    pcie_completer #(.ROOT_PORT(ROOT_PORT),.MAX_PAYLOAD(MAX_PAYLOAD),
        .BAR0_BYTES(BAR0_BYTES)) completer(
        .*,.rx_valid(rx_tlp_valid[1:0]),.rx_ready(rx_ready[1:0]),
        .rx_tlp(rx_tlp[2*TLP_W-1:0]),.rx_len(rx_dwords[21:0]),.np_oversize(rx_oversize[1]),
        .cpl_valid(tx_valid[2]),.cpl_ready(tx_ready[2]),.cpl(tx_tlp[2*TLP_W+:TLP_W]),
        .cpl_len(tx_dwords[32:22]));
    pcie_messages #(.ROOT_PORT(ROOT_PORT)) messages(
        .*,.report(notify),.valid(send_msg),.ready(tx_ready[0]),.packet(msg),
        .quiescent(~|{outstanding,transactions_pending,completer_busy,rx_tlp_valid[1]}));

    // MSI uses an ordinary posted write. The payload remains little-endian.
    wire [127:0] msi_header=request_header(MWR,msi_address,0,bdf,0,0,1,4'hf,0);
    wire [159:0] msi=msi_header[5] ? {16'h0,msi_data,msi_header} :
                     {32'h0,16'h0,msi_data,msi_header[95:0]};
    // Keep the current Posted offer while stalled. After each transfer
    // give the other source the next opportunity. Messages retain priority.
    logic irq_turn;
    // Select DMA or MSI while the message queue resolves its priority.
    wire irq_enabled=!ROOT_PORT && bus_master && msi_enable && dl_active && !stop_app;
    wire dma_first=rq_valid[0] && !irq_turn;
    wire select_dma=dma_first || !(irq_enabled && irq_valid);
    always_ff @(posedge clk)
        if (!rst_n || !dl_active || !tx_valid[0]) irq_turn<=0;
        else if (!send_msg) irq_turn<=tx_ready[0] ? select_dma : !select_dma;
    assign irq_ready=&{irq_enabled,!dma_first,!send_msg,tx_ready[0]};
    assign rq_ready={tx_ready[1],tx_ready[0] && select_dma && !send_msg};
    assign tx_valid[0]=send_msg || !select_dma || rq_valid[0];
    assign tx_valid[1]=rq_valid[1];
    assign tx_tlp[0+:TLP_W]=send_msg ? TLP_W'(msg) : select_dma ? rq_tlp[0+:TLP_W] : TLP_W'(msi);
    assign tx_tlp[TLP_W+:TLP_W]=rq_tlp[TLP_W+:TLP_W];
    assign tx_dwords[10:0]=send_msg ? 4 : select_dma ? rq_len[10:0] : (msi_header[5] ? 5 : 4);
    assign tx_dwords[21:11]=rq_len[21:11];
endmodule
