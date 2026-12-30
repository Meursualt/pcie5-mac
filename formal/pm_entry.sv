// PCI-PM entry, Base 5.0 sections 4.2.6.5 and 5.2. Cut at the L0
// handshake, then follow the real LTSSM to sleep or Recovery.RcvrLock.
module proof_pm_entry #(parameter bit ROOT=0) (
    input logic clk, deep, drained, step, pending, rx_error, framing_error, faster,
    input logic [2:0] gen,
    input logic [1:0] eios, second, ts, ts2, exit_os, rx_valid, rx_elec_idle
);
    import pcie_pkg::*;
    wire [5:0] state;
    wire [1:0] active, tx_enable;
    wire [3:0] request, target_power;
    wire link_up, stop_stream, got_eios, force_exit, capture_data;
    wire high=gen>=3;
    wire [4:0] rate=faster && !high ? 2 : faster && gen==3 ? 3 : 5'(gen)-1'b1;
    logic [4:0] period_code;
    // At low rates this input represents a known cut ahead of
    // retirement. At high rates good data can still be in flight.
    wire pm_rx_pending=pending;
    wire sending=state==PM_EIOS, waiting=state==PM_WAIT;
    wire closing=state==PM_EXIT || state==RC_EXIT;
    wire asleep=state==L1_ENTRY || state==L2_IDLE;
    logic first=1, live=1;
    logic [2:0] speed;
    logic l2;

    // Only participating lanes count. A second event can carry EIOS
    // behind a legacy SKP or a truncated 128b/130b block.
    wire [1:0] train=ts & (~eios | (second & {2{!high}}));
    wire [1:0] wake_os=exit_os & ~(eios | ts);
    wire [1:0] tail=eios & second;
    wire [7:0] os_kind, os_tail;
    for (genvar i=0;i<2;i++) begin : lane
        assign os_kind[4*i+:4]=train[i] ? (ts2[i] ? OS_TS2 : OS_TS1) :
                               tail[i] ? (high ? OS_BAD : OS_SKP) : eios[i] ? OS_EIOS : OS_EIEOS;
        assign os_tail[4*i+:4]=tail[i] ? OS_EIOS : OS_DATA;
    end
    wire peer=|(eios & active);
    wire training=|(train & active) || (high && |(wake_os & active));
    // At this boundary RxValid represents lock with no queued symbols.
    // Keep true RX faults separate from lock loss after the first EIOS.
    wire missing=|(active & ~rx_valid & ~rx_elec_idle);
    wire recovery_req=rx_error || framing_error || (missing && !got_eios);

    // W32 transmitter contract: EDS may take arbitrary time to drain.
    // Once the first word is accepted the rest of that block is fixed,
    // even if the command changes. A Gen2 EIOSQ contains two short sets.
    logic [2:0] words=0;
    wire committed=high && words!=0;
    wire [3:0] sent=sending ? (committed ? OS_EIOS : request) : OS_DATA;
    wire finished=sending && step && (!high || words==3);
    wire stream_paused=closing && drained;
    pcie_ltssm #(.LANES(2),.PIPE_WIDTH(32),.ROOT_PORT(ROOT)) dut(
        .clk,.rst_n(1'b1),.enable(1'b1),.state,.link_up,.active,.tx_enable,.target_power,
        .gen,.target_speed(gen),.pclk_rate(rate),.target_pclk(rate),.clock_request('0),
        .pipe_ready(1'b1),.at_p1('0),.detect_done('0),.detected('0),.rx_elec_idle,.rx_valid,
        .dl_active(1'b1),.recovery_req,.framing_error,.pm_rx_pending,.got_eios,
        .enter_sleep(first),.enter_l2(deep),.wake_link('0),.retrain('0),.link_disable('0),
        .hot_reset('0),.received_dllp('0),.disable_bypass('0),.auto_speed_disable(1'b1),
        .extended_sync('0),.force_eq('0),.select_deemphasis('0),.enter_compliance('0),
        .modified_compliance('0),.compliance_sos('0),.compliance_preset('0),.tx_margin('0),
        .loop_end('0),.os_valid(eios | train | wake_os),.os_kind,.os_tail,.ts2,
        .inverted('0),.link_pad('0),.lane_pad('0),.disable_pair('0),.run('0),.idles('0),
        .last_ts('0),.set_start('0),.request,.sent,.finished,.stream_paused,.stop_stream,
        .force_exit,.capture_data,.packet_start('0),.eq_accepted('0),.setting_error('0));

    always_comb begin
        assume(gen>=1 && gen<=5);
        if (first) begin
            assume(state==L0 && link_up && |active);
            // RP is responding to PM_Enter and sees the first EIOS.
            // EP receives PM_Request_Ack, possibly with a framing error.
            if (ROOT) assume(peer);
        end else assume(gen==speed && deep==l2 && rate==period_code);
    end

    // Remember independent RX events across TX boundaries. The ordinary
    // silence detector is an additional fault source outside this proof.
    logic [1:0] seen_lanes=0;
    logic aborted=0;
    wire seen=|seen_lanes;
    wire fault=rx_error || framing_error || training || (!high && pending) || dut.inferred_idle ||
               (missing && !seen && !peer);
    wire cut_only=!high && pending && !rx_error && !framing_error && !missing &&
                  !training && !dut.inferred_idle;
    wire redirect=high && !committed && (aborted || framing_error || training);
    wire [2:0] length=high ? 4 : gen==2 ? 2 : 1;
    wire last=step && words+1'b1==length;
    wire [5:0] sleep_state=deep ? L2_IDLE : L1_ENTRY;
    wire decision=waiting || (sending && last);
    wire transient_cleared=!high && (seen || peer) && !fault;
    // Negotiated PCLK in ns. Saturate at the first legal Recovery boundary
    // after three nominal 16 ns ticks (Table 8-7).
    logic [5:0] ns=0;
    logic [5:0] expected=L0;
    logic final_pulse=0, wait_pulse=0, blocked=0, lag=0;
    always_ff @(posedge clk) begin
        first<=0;
        speed<=gen; l2<=deep; period_code<=rate;
        if (asleep || state==RC_LOCK) live<=0;
        seen_lanes<=seen_lanes | (eios & active);
        aborted<=!(decision && transient_cleared) && (aborted || fault);
        if (sending && step) words<=words+1'b1;
        if (waiting && ns<48) ns<=ns+(6'd16>>rate);
        if (fault) begin
            final_pulse<=!aborted && sending && last && rx_error && !framing_error && !training;
            wait_pulse<=!aborted && waiting && ns<48 && rx_error;
        end
        if (waiting && pm_rx_pending && (seen || peer)) blocked<=1;
        if (state==PM_EXIT && missing && !peer) lag<=1;

        // Recovery before local EIOS can start directly after draining.
        // Once committed, do not shorten the set or skip electrical idle.
        if (first) expected<=fault ? RC_EXIT : PM_EXIT;
        else if (closing) begin
            if (fault || aborted) expected<=drained ? RC_LOCK : RC_EXIT;
            else if (drained) expected<=PM_EIOS;
        end else if (sending && redirect) expected<=RC_LOCK;
        else if (decision) begin
            if (transient_cleared) expected<=sleep_state;
            else if (aborted || fault) expected<=ns>=48 ? RC_LOCK : PM_WAIT;
            else if (pm_rx_pending || !(seen || peer)) expected<=PM_WAIT;
            else expected<=sleep_state;
        end
    end

    always_comb if (live) begin
        assert(state==expected && link_up && |active);
        assert(first || closing || sending || waiting || asleep || state==RC_LOCK);
        assert(first==(state==L0));
        if (first) assert(!seen && !aborted);
        if (first || closing || sending || waiting) assert(capture_data);
        assert(stop_stream==closing && target_power==0);
        if (closing) begin
            assert(request==OS_DATA && tx_enable==active);
            assert(aborted==(state==RC_EXIT));
        end
        if (first || state==PM_EXIT || sending || waiting) assert(got_eios==(seen || peer));
        if (state==PM_EXIT || sending || waiting) assert(dut.idle_seen==seen);
        if (sending || waiting) assert(dut.received==aborted);
        if (sending) begin
            assert(tx_enable==active && words<length);
            if (gen==2) assert(dut.count==words);
            if (!committed) assert(request==(redirect ? OS_EIEOS : OS_EIOS));
        end else if (first || closing) assert(words==0);
        if (waiting) begin
            assert(tx_enable==0 && words==length);
            if (ns<48) assert({dut.ticks,dut.prescale}==4*ns);
            else assert(dut.ticks>=3);
        end else if (!asleep && state!=RC_LOCK) assert(ns==0);
        if (asleep) assert(seen && !aborted && words==length && !tx_enable);
        if (state==RC_LOCK) assert(aborted && force_exit==(gen>1));

        cover(first && cut_only);
        cover(state==PM_EXIT && drained && cut_only);
        cover(first && framing_error && !rx_error && !missing && !training && !dut.inferred_idle);
        cover(state==PM_EXIT && !drained && rx_error && !framing_error);
        cover(state==PM_EXIT && drained && rx_error && !framing_error);
        cover(sending && high && !words && step && framing_error && !aborted && !training);
        cover(sending && high && !words && step && aborted && !fault);
        cover(sending && gen==2 && words==1 && step && aborted && !fault);
        cover(state==RC_LOCK && gen==3 && final_pulse && seen && !fault);
        cover(state==RC_LOCK && gen==5 && wait_pulse && seen && !fault);
        cover(waiting && seen && ns>=48 && !aborted && pm_rx_pending && rx_error);
        cover(first && !high && |(train & tail & active) && !rx_error && !framing_error);
        cover(state==L1_ENTRY && gen==2);
        cover(state==L2_IDLE && high && blocked);
        if (!ROOT) begin
            // A Gen1 x2/x4 EP at 250 MHz may already have left L0
            // when the next PIPE word reports a fault after PM_Request_Ack.
            cover(sending && gen==1 && rate==2 && !step && cut_only && !aborted && !seen && !peer);
            cover(sending && high && last && !seen && |(tail & active) && pm_rx_pending && !aborted && !fault);
            cover(waiting && gen==2 && rate==2 && aborted && !seen && peer && ns<48 && !fault);
            cover(waiting && !seen && peer && !pm_rx_pending && !aborted && !fault);
        end
        if (ROOT) cover(state==L1_ENTRY && active==3 && seen_lanes==2 && lag);
    end
endmodule
