// Model the CSR interface across a PCI-PM handshake. Repeated writes
// can coalesce. A fresh request can also arrive at DL_Down.
module proof_pm_retrain (
    input logic clk, advance, l2, drop, write_request, acknowledge
);
    import pcie_pkg::*;
    typedef enum logic [3:0] {
        RESET, PRE, LAST, DRAIN, SEND, WAIT_PEER, ENTER, ASLEEP,
        EXIT_L1, OFF, DOWN, RECONNECT, FIRST, COMMAND, RECOVER, DONE
    } phase_t;
    phase_t phase=RESET;
    wire rst_n=phase!=RESET;
    wire up=phase!=DOWN && phase!=RECONNECT;
    wire write=write_request && ((phase>=PRE && phase<=ASLEEP) || phase==DOWN);
    wire clear=acknowledge && phase==DONE;
    logic [5:0] state;
    logic pending, notify, replaced, coalesced;
    // Branches are chosen without consulting the DUT's command or status.
    always_comb case (phase)
        DRAIN: state=PM_EXIT;
        SEND: state=PM_EIOS;
        WAIT_PEER: state=PM_WAIT;
        ENTER: state=L1_ENTRY;
        ASLEEP: state=L1_IDLE;
        OFF: state=L2_IDLE;
        DOWN: state=DET_QUIET;
        RECONNECT: state=CFG_IDLE;
        EXIT_L1,RECOVER: state=RC_LOCK;
        COMMAND: state=RC_EXIT;
        default: state=L0;
    endcase
    always_ff @(posedge clk) begin
        if (phase==RESET) begin
            replaced<=0; coalesced<=0;
        end else begin
            if (phase==DOWN) replaced<=pending && write;
            if (phase==SEND && pending && write) coalesced<=1;
        end
        if (phase==RESET || phase==DOWN || phase==OFF) begin
            pending<=write;
            notify<=0;
        end else if (write) begin
            pending<=1;
            notify<=1;
        end else if (clear) notify<=0;
        case (phase)
            RESET: phase<=PRE;
            PRE: phase<=LAST;
            LAST: phase<=DRAIN;
            DRAIN: if (advance) phase<=SEND;
            // Allow a delayed peer even when the integrated RP already saw EIOS.
            SEND: if (advance) phase<=l2 ? OFF : ENTER;
                  else phase<=WAIT_PEER;
            WAIT_PEER: if (advance) phase<=l2 ? OFF : ENTER;
            ENTER: if (advance) phase<=ASLEEP;
            // Without a pending command this represents an external wake.
            ASLEEP: if (advance) phase<=EXIT_L1;
            EXIT_L1: if (advance) phase<=drop ? DOWN : FIRST;
            OFF: if (advance) phase<=DOWN;
            DOWN: phase<=RECONNECT;
            RECONNECT: if (advance) phase<=FIRST;
            FIRST: phase<=pending ? COMMAND : DONE;
            COMMAND: if (advance) phase<=RECOVER;
            RECOVER: if (advance) phase<=DONE;
            DONE: ;
        endcase
    end

    wire [31:0] status;
    wire retrain, irq;
    pcie_config #(.ROOT_PORT(1),.LANES(2),.MAX_GEN(5)) dut(
        .clk,.rst_n,.hot_reset('0),.state,.link_up(up),.dl_up(up),.dl_active(up),
        .gen(3'd5),.link_width(5'd2),.write(write || clear),.addr(12'h070),
        .be(write ? 4'h3 : 4'h8),.wdata(write ? 32'h420 : 32'h40000000),
        .rdata(status),.retrain,.legacy_irq(irq),
        .target_id('0),.trained_presets('0),.margin_status('0),
        .tx_precode('0),.eq_status('0),.eq_event('0),.enhanced_rx('0),
        .bw_event('0),.gen2_deemphasis('0),.retimers('0),.lane_error('0),
        .parity_error('0),.first_parity_error('0),.second_parity_error('0),
        .feature_valid('0),.transactions_pending('0),.remote_features('0),
        .errors('0),.rx_poison('0),.rx_poison_cpl('0),.signaled_ca('0),
        .received_ca('0),.received_ur('0),.sent_serr('0),.pme('0),
        .pme_id('0),.remote_errors('0),.report('0),.slot_power('0));
    always_comb if (rst_n) begin
        if (phase<=DOWN) assert(pending==notify);
        if (phase!=DONE) assert(dut.retrain_busy==notify);
        if (phase<=ASLEEP || phase==FIRST) assert(status[27]==pending);
        if (phase==ASLEEP || (phase>=EXIT_L1 && phase<=FIRST && phase!=OFF))
            assert(retrain==pending);
        if (phase==OFF) assert(!retrain && !status[27]);
        if (phase==COMMAND || phase==RECOVER) assert(!retrain && pending);
        // Only the Link Bandwidth Management interrupt is enabled.
        if (notify) assert(dut.link_ctl[10]);
        assert(!dut.msi_enable && !dut.command[10] && !dut.notify_change &&
               !dut.root_control[3] && !dut.eq_irq_enable && !dut.link_ctl[11]);
        if (phase==COMMAND || phase==RECOVER || phase==EXIT_L1 || phase==RECONNECT)
            assert(status[27]);
        if (phase==DONE) assert(!retrain && !status[27]);
        assert(status[30]==(phase==DONE && notify));
        assert(irq==status[30]);
        cover(phase==OFF && pending);
        cover(phase==DONE && replaced && pending && !irq);
        cover(phase==DONE && coalesced && irq);
        cover(phase==FIRST && pending && !notify);
        cover(phase==FIRST && pending && notify);
        cover(phase==DONE && irq && clear);
    end
endmodule
