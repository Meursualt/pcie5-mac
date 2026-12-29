// PCI-PM transition handshake. The upstream-facing component finishes the
// PMCSR Completion / PME_TO_Ack before requesting electrical idle.
module pcie_pm #(
    parameter bit ROOT_PORT=0
) (
    input  logic clk, rst_n, tick_us, dl_active, in_l0, d3hot, turn_off_seen, turn_off_ack,
    input  logic outstanding, transactions_pending, tl_pending, have_fc,
    input  logic rx_pm_l1, rx_pm_l23, rx_pm_ack, rx_pm_aspm, got_eios, idle_reached,
    input  logic [4:0] pclk_rate,
    input  logic reply_ready,
    output logic aspm_reject,
    output logic block_tlp, pm_valid, ack_only, enter_sleep, enter_l2,
    output logic [7:0] pm_type
);
    import pcie_dl_pkg::*;
    localparam logic [2:0] RUN=0, DRAIN=1, REQUEST=2, RESPOND=3, SLEEP=4, RESUME=5;
    logic [2:0] phase;
    logic [1:0] awake_us;
    wire request_in=rx_pm_l1 || rx_pm_l23;
    wire done=(!ROOT_PORT && phase==REQUEST && rx_pm_ack) ||
              (ROOT_PORT && phase==RESPOND && got_eios);
    // PMCSR changes state as its Completion enters the single return slot.
    // Stop new scheduling once that slot drains and credits are sufficient.
    wire start_entry=ROOT_PORT ? request_in :
        (turn_off_seen ? turn_off_ack : d3hot && awake_us==2) &&
        !tl_pending && !transactions_pending && have_fc;
    assign block_tlp=in_l0 && (phase!=RUN || start_entry);
    assign pm_valid=phase==REQUEST || phase==RESPOND;
    assign ack_only=phase==RESPOND;
    assign pm_type=ack_only ? PM_ACK : enter_l2 ? PM_L23 : PM_L1;
    assign enter_sleep=done || phase==SLEEP;

    // No ASPM L1 support. Reply once per request sequence with a posted
    // PM_Active_State_Nak. The 9.5 us gap counts only time in L0 (5.4.1.2.1).
    logic reject_pending;
    logic [15:0] gap;
    wire [15:0] step=16'd64>>pclk_rate;
    assign aspm_reject=ROOT_PORT && dl_active &&
        (reject_pending || (in_l0 && rx_pm_aspm && gap<=step));
    always_ff @(posedge clk) begin
        // Recovery cancels an unsent rejection. Wait for the restarted
        // request (5.2). A NAK already accepted by DL keeps its gap.
        if (!rst_n || !dl_active || (!in_l0 && reject_pending)) begin
            reject_pending<=0; gap<=0;
        end else begin
            reject_pending<=aspm_reject && !reply_ready;
            if (in_l0) gap<=rx_pm_aspm ? 16'd38000 : gap>step ? gap-step : 0;
        end
    end

    always_ff @(posedge clk) begin
        if (!rst_n || !dl_active) begin
            phase<=RUN; awake_us<=0; enter_l2<=0;
        end else begin
            // Give the waking port time to send its request before another
            // PCI-PM entry. Repeated D3hot reads must not restart this window.
            if (!in_l0) awake_us<=0;
            else if (!d3hot) awake_us<=2;
            else if (tick_us && awake_us<2) awake_us<=awake_us+1'b1;
            // Base 5.0 section 5.2. An interrupted initiator restarts the
            // handshake ahead of TLPs that were queued while it was blocked.
            if (!in_l0) phase<=!ROOT_PORT && phase!=RUN && !idle_reached ? RESUME : RUN;
            else if (phase==RESUME) phase<=outstanding ? DRAIN : REQUEST;
            else if (done) phase<=SLEEP;
            else case (phase)
                RUN: if (start_entry) begin
                    enter_l2<=ROOT_PORT ? rx_pm_l23 : turn_off_seen;
                    phase<=DRAIN;
                end
                // An RP can have acknowledged the TLP on the Link while an
                // older Posted write still hides PM_PME and PME_TO_Ack (5.3.3.2.1).
                DRAIN: if (!outstanding && (!ROOT_PORT || !enter_l2 || turn_off_ack))
                    phase<=ROOT_PORT ? RESPOND : REQUEST;
                default: ;
            endcase
        end
    end
endmodule
