module pcie_dl #(
    parameter int LANES=4, PIPE_WIDTH=32, MAX_PAYLOAD=128,
    parameter int RETRY_DEPTH=16, RX_DEPTH=8, CPL_DEPTH=32, POST_CFG_W=1,
    parameter bit ROOT_PORT=0,
    localparam int TLP_W=8*(MAX_PAYLOAD+20), BYTES=LANES*PIPE_WIDTH/8
) (
    input  logic clk, rst_n, link_up, in_l0, tx_hold, capture_data,
    input  logic [2:0] gen, mps,
    input  logic [4:0] link_width, pclk_rate,
    input  logic symbol_step, tx_take, pause_req,
    input  logic [3:0] block_offset,
    output logic stream_paused,
    output logic [8*BYTES-1:0] tx_data,
    output logic [BYTES-1:0] tx_k,
    input  logic rx_valid, block_start, os_boundary, rx_error,
    input  logic [8*BYTES-1:0] rx_data,
    input  logic [BYTES-1:0] rx_k,
    input  logic link_disable, feature_enable, extended_sync,
    output logic dl_up, dl_active, scaled, feature_valid, received_dllp,
    output logic [22:0] remote_features,
    input  logic [2:0] tx_valid,
    input  logic [3*TLP_W-1:0] tx_tlp,
    input  logic [32:0] tx_dwords,
    output logic [2:0] tx_ready,
    input  logic [POST_CFG_W-1:0] posted_cfg,
    input  logic [41:0] io_cfg,
    output logic [POST_CFG_W-1:0] rx_posted_cfg,
    output logic [2:1] rx_oversize,
    output logic [1:0] rejected_poison,
    output logic rx_np_upstream, old_post, posted_full,
    output logic [$clog2(CPL_DEPTH):0] rx_cpl_level,
    output logic [$clog2(RX_DEPTH):0] rx_cpl_prior,
    output logic [2:0] rx_tlp_valid,
    output logic [3*TLP_W-1:0] rx_tlp,
    output logic [32:0] rx_dwords,
    input  logic [2:0] rx_ready,
    input  logic pm_valid, block_tlp, ack_only, aspm_reject,
    output logic have_fc,
    input  logic [7:0] pm_type,
    output logic pm_ready, rx_pm_l1, rx_pm_l23, rx_pm_ack, rx_pm_aspm,
    output logic recovery_req, outstanding,
    output logic bad_tlp, bad_dllp, replay_timeout, replay_rollover, protocol_error,
    output logic fc_error, overflow, framing_error, expect_os, malformed_tlp,
    output logic [LANES-1:0] framing_lane
);
    import pcie_dl_pkg::*;
    localparam int NT=(BYTES+19)/20, ND=(BYTES+7)/8;
    wire legacy=gen<3;
    wire [NT-1:0] tv, bad, accept;
    wire [NT*TLP_W-1:0] packets;
    wire [NT*11-1:0] sizes;
    wire [NT*12-1:0] numbers;
    // Ack/Nak processing starts in DL_Feature or FC_INIT1, before DL_Up.
    wire dllp_enabled, crc_error;
    wire [ND-1:0] decoded;
    // The framer registers its result on the last beat of each DLLP.
    logic enabled_q;
    always_ff @(posedge clk) enabled_q<=rst_n && dllp_enabled;
    wire receive_dllp=enabled_q && link_up;
    wire [ND-1:0] dv=receive_dllp ? decoded : '0;
    assign bad_dllp=receive_dllp && crc_error;
    assign received_dllp=|dv;
    wire [32*ND-1:0] dllps;
    wire receiving, interrupted_tlp, queued_ack, duplicate, first_ack, duplicate_due, fc_valid, pending_tlp, new_ready, sent_tlp, new_end, ready;
    wire [31:0] ack_dllp, fc_dllp, lcrc;
    wire [2:0] credit_ok;
    wire [26:0] costs, returned;
    wire fc_timeout, both_due;
    wire [TLP_W-1:0] packet;
    wire [10:0] length;
    wire [11:0] seq;
    // A pending ASPM rejection is the next new TLP, even if it must
    // wait for a Posted credit. Retry and DLLP traffic still progress.
    wire [2:0] eligible=credit_ok & (tx_valid & (block_tlp ? 3'd0 : aspm_reject ? 3'd1 : 3'd7));
    logic [1:0] rr, selected;
    // With traffic in both directions, a single cumulative Ack or
    // UpdateFC can cover several TLPs. Empty transmit slots still serve
    // control immediately. The shortest Ack limit is 48 / 99 / 144
    // symbol times respectively (Base 5.0 Tables 3-7 through 3-9).
    logic [5:0] ack_age, fc_age;
    logic [1:0] fc_burst;
    logic pair_served;
    wire [5:0] budget=gen==1 ? 6'd12 : gen==2 ? 6'd24 : 6'd32;
    wire replaying, busy;
    // During replay a fresh duplicate Ack can wait one beat. A stream of
    // duplicate TLPs must not crowd out the replay STP (3.6.2.1).
    wire prompt=ack_dllp[7:0]==NAK || (duplicate_due && (!replaying || ack_age!=0));
    // At 2.5 GT/s x16 the 48-symbol limit includes compensation
    // lookahead, a possible SKP and a PM turn. Allow two beats to aggregate.
    wire short_ack=LANES==16 && PIPE_WIDTH==32 && gen==1 && link_width==16;
    // A Gen1 x1 4 KiB write without TD plus four SKPs takes 4136 of
    // 4143 symbol times in Table 3-7. A replay may use an older MPS.
    wire large_mps=MAX_PAYLOAD>=512 && gen==1 && link_width<16 && (mps>=2 || replaying);
    wire first_slot=PIPE_WIDTH>8 && MAX_PAYLOAD>=2048 && gen==1 && link_width<=2 &&
                    (mps>=4 || replaying);
    // A narrow link can finish just one TLP. Send its Ack now
    // instead of leaving a bubble, even if both FC pools are due.
    // The next slot after a duplicate may be the only opening for replay.
    wire ack_valid=queued_ack || (first_slot && first_ack);
    wire urgent=prompt || large_mps || ack_age>=(short_ack ? 6'd8 : budget);
    wire priority_fc=fc_burst[0] || fc_age>=budget;
    // At x16 W32, each DLLP leaves three idle symbol times. Two
    // intervening DLLPs would make the legacy PM gap 9 instead of <=8.
    logic pm_turn;
    wire pm_priority=ack_only || (pm_valid && pm_turn);
    // Resolve control contents before TLP credit checks finish. A normal
    // Ack or UpdateFC fills an idle slot, but a due one preempts data.
    wire ack_due=!pm_priority && ack_valid && urgent;
    wire fc_due=!pm_priority && fc_valid && (priority_fc || !dl_active);
    wire fill=!ack_only && !pm_valid;
    wire choose_ack=ack_due || (fill && ack_valid && !fc_valid);
    wire want_fc=fc_due || (fill && fc_valid);
    wire want_pm=pm_valid && dl_active;
    wire control_valid=|{choose_ack,want_fc,want_pm};
    // A receive END can already be several symbols old
    // when sequence checking starts. Let DLLPs use this boundary.
    wire near_end;
    localparam int B=PIPE_WIDTH/8;
    wire [2*B-1:0] keys=(2*B)'(rx_k);
    wire tail=receiving && rx_valid && (|keys[B-1:0] || (link_width==2 && |keys[2*B-1:B]));
    wire receiver_error=(rx_error && receiving) || interrupted_tlp;
    wire check_first=first_slot && (tv[0] || near_end || tail || receiver_error);
    wire offer_tlp=pending_tlp && !check_first;
    wire send_control=offer_tlp ? (ack_due || fc_due || want_pm) : control_valid;
    wire [31:0] control=choose_ack ? ack_dllp : want_fc ? fc_dllp : {24'b0,pm_type};
    // A replay pass starts at a fresh beat so the end of a preceding
    // TLP cannot start its retry timer.
    wire tx_enabled=in_l0 && !tx_hold;
    wire offer=tx_enabled && (!replaying || !busy);
    wire tx_grant=ready && offer;
    wire data_grant=tx_grant && !send_control && !check_first;
    wire ack_grant=tx_grant && send_control && choose_ack;
    wire fc_grant=tx_grant && send_control && !choose_ack && want_fc;
    assign pm_ready=tx_grant && !choose_ack && !want_fc && want_pm;
    assign recovery_req=framing_error || replay_rollover || fc_timeout;
    assign tx_ready=new_ready ? (3'b001<<selected) & eligible : 0;
    for (genvar i=0;i<3;i++)
        assign costs[9*i+:9]=data_credits(tx_tlp[TLP_W*i+:32]);

    // The arbiter never holds a blocked NP request ahead of Posted traffic
    // or Completions. The accepted order is the transmission order.
    always @* case (rr)
        0: selected=eligible[0] ? 0 : eligible[1] ? 1 : 2;
        1: selected=eligible[1] ? 1 : eligible[2] ? 2 : 0;
        default: selected=eligible[2] ? 2 : eligible[0] ? 0 : 1;
    endcase
    always_ff @(posedge clk) begin
        if (!rst_n || !link_up) begin rr<=0; fc_age<=0; ack_age<=0; pm_turn<=0; fc_burst<=0; pair_served<=0; end
        else begin
            if (|tx_ready) rr<=selected==2 ? 0 : selected+1'b1;
            if (!pm_valid || tx_grant) pm_turn<=pm_valid && (choose_ack || want_fc);
            // At x2 W32 a minimum read ends every 2 or 3 beats.
            // Both pools get one priority pair per waiting TLP (2.6.1.2).
            if (!first_slot || !pending_tlp || data_grant)
                pair_served<=0;
            else if (fc_grant && fc_burst==1) pair_served<=1;
            if (!tx_enabled) fc_burst<={2{dl_active}};
            else if (!fc_valid) fc_burst<=0;
            else if (fc_grant) fc_burst<={1'b0,fc_burst[1] || (!fc_burst[0] && both_due && !pair_served)};
            if (!fc_valid || fc_grant) fc_age<=0;
            else if (symbol_step && !priority_fc) fc_age<=fc_age+6'(PIPE_WIDTH/8);
            if (!ack_valid || ack_grant) ack_age<=0;
            else if (prompt || large_mps) ack_age<=budget;
            else if (symbol_step && !urgent) ack_age<=ack_age+6'(PIPE_WIDTH/8);
        end
    end
    // Decode all positions in parallel. The first L1/L23 request wins
    // in wire order. ACK and ASPM indications are independent events.
    wire [ND-1:0] l1, l23, pm_ack, pm_aspm;
    for (genvar i=0;i<ND;i++) begin : decode_pm
        wire [7:0] kind=dllps[32*i+:8];
        assign l1[i]=dv[i] && kind==PM_L1;
        assign l23[i]=dv[i] && kind==PM_L23;
        assign pm_ack[i]=dv[i] && kind==PM_ACK;
        assign pm_aspm[i]=dv[i] && kind==PM_ASPM;
    end
    wire [ND-1:0] requests=l1 | l23;
    wire [ND-1:0] oldest=requests & -requests;
    assign rx_pm_l1=|(oldest & l1);
    assign rx_pm_l23=|(oldest & l23);
    assign rx_pm_ack=|pm_ack;
    assign rx_pm_aspm=|pm_aspm;

    pcie_rx_framer #(.LANES(LANES),.PIPE_WIDTH(PIPE_WIDTH),.MAX_PAYLOAD(MAX_PAYLOAD)) deframe(
        .clk,.rst_n,.clear(!capture_data || rx_error),.legacy,.link_width,.valid(rx_valid),
        .block_start,.os_boundary,.data(rx_data),.data_k(rx_k),.tlp_valid(tv),.bad_tlp(bad),
        .tlp(packets),.dwords(sizes),.seq(numbers),.dllp_valid(decoded),.dllp(dllps),
        .bad_dllp(crc_error),.framing_error,.framing_lane,.expect_os,.stream_end(),.receiving_tlp(receiving),.interrupted_tlp,.near_end);
    pcie_sequence_rx #(.NT(NT)) seq_check(
        .clk,.rst_n,.link_up(dl_up),.receiver_error,.ack_grant,
        .merge_ack(first_slot || (BYTES>=16 && large_mps && link_width>=5'(128/PIPE_WIDTH))),
        .valid(tv),.corrupt(bad),.seq(numbers),.accept,.ack_valid(queued_ack),.bad_tlp,.duplicate,.first_ack,.duplicate_due,.ack_dllp);
    // An oversized frame bypasses all queues. Its DW0 is retained for
    // PCI parity status only after LCRC, sequence and length checks.
    wire [1:0] kind0=credit_class(packets[7:0]);
    wire poison0=accept[0] && sizes[10:0]>11'(TLP_W/32) &&
                 pcie_tlp_pkg::complete_poison(packets[31:0],sizes[10:0]);
    assign rejected_poison={poison0 && kind0==COMPLETION,poison0 && kind0!=INVALID};
    wire [NT-1:0] np_route;
    for (genvar i=0;i<NT;i++)
        if (ROOT_PORT && POST_CFG_W==pcie_tlp_pkg::POST_CFG_W)
            assign np_route[i]=pcie_tlp_pkg::upstream_np(packets[i*TLP_W+:128],posted_cfg,io_cfg);
        else assign np_route[i]=posted_cfg[0];
    pcie_rx_queues #(.TLP_W(TLP_W),.NT(NT),.DEPTH(RX_DEPTH),.CPL_DEPTH(CPL_DEPTH),
        .POST_CFG_W(POST_CFG_W),.ROOT_PORT(ROOT_PORT)) store(
        .clk,.rst_n,.link_up(dl_up),.accept,.np_route,.packets,.sizes,.posted_cfg,.rx_posted_cfg,.rx_np_upstream,.old_post,.posted_full,
        .valid(rx_tlp_valid),.rx_cpl_level,.rx_cpl_prior,.rx_oversize,
        .ready(rx_ready),.data(rx_tlp),.dwords(rx_dwords),.returned,.overflow,.malformed_tlp);
    pcie_flow #(.MAX_PAYLOAD(MAX_PAYLOAD),.RX_DEPTH(RX_DEPTH),.ND(ND)) flow(
        .clk,.rst_n,.link_up,.link_disable,.in_l0,.tx_enabled,.feature_enable,.extended_sync,.pclk_rate,.mps,
        .old_post,.posted_full,.dllp_valid(dv),.dllp(dllps),.received_tlp(|tv),.consume(tx_ready),
        .released(rx_tlp_valid & rx_ready),.costs,.returned,.grant(fc_grant),
        .credit_ok,.valid(fc_valid),.both_due,.dllp_enabled,.dl_up,.dl_active,.scaled,.feature_valid,.remote_features,
        .fc_error,.fc_timeout,.have_fc,.packet(fc_dllp));
    pcie_replay #(.TLP_W(TLP_W),.DEPTH(RETRY_DEPTH),.ND(ND),.PIPE_WIDTH(PIPE_WIDTH)) retry(
        .clk,.rst_n,.link_up(dllp_enabled),.in_l0(tx_enabled),.extended_sync,.symbol_step,
        .dllp_valid(dv),.dllp(dllps),.new_valid(|eligible),
        .new_tlp(tx_tlp[selected*TLP_W+:TLP_W]),.new_len(tx_dwords[selected*11+:11]),
        .new_ready,.grant(data_grant),.sent_tlp,.new_end,.valid(pending_tlp),
        .packet,.dwords(length),.seq,.lcrc,.replaying,.outstanding,.protocol_error,
        .timeout(replay_timeout),.retrain(replay_rollover));
    pcie_tx_framer #(.LANES(LANES),.PIPE_WIDTH(PIPE_WIDTH),.MAX_PAYLOAD(MAX_PAYLOAD)) frame(
        .clk,.rst_n,.link_up,.legacy,.link_width,
        .busy,.valid(offer && (control_valid || offer_tlp)),.is_dllp(send_control),
        .packet,.dllp(control),.dwords(length),.seq,.lcrc,
        .ready,.sent_tlp,.new_end,.step(tx_take),.pause_req,.block_offset,.paused(stream_paused),
        .data(tx_data),.data_k(tx_k));
endmodule
