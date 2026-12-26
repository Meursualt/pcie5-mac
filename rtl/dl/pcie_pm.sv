// PCI-PM transition handshake. The upstream-facing component finishes the
// PMCSR Completion / PME_TO_Ack before requesting electrical idle.
module pcie_pm #(
    parameter bit ROOT_PORT=0
) (
    input  logic clk, rst_n, tick_us, dl_active, in_l0, d3hot, turn_off_seen, turn_off_ack,
    input  logic outstanding, transactions_pending, tl_pending, have_fc,
    input  logic pm_received, got_eios, idle_reached,
    input  logic [7:0] pm_rx_type,
    output logic block_tlp, pm_valid, ack_only, enter_sleep, enter_l2,
    output logic [7:0] pm_type
);
    import pcie_dl_pkg::*;
    localparam logic [2:0] RUN=0, DRAIN=1, REQUEST=2, RESPOND=3, SLEEP=4, RESUME=5;
    logic [2:0] phase;
    logic [1:0] idle_us;
    wire request_in=pm_received && (pm_rx_type==PM_L1 || pm_rx_type==PM_L23);
    wire done=(!ROOT_PORT && phase==REQUEST && pm_received && pm_rx_type==PM_ACK) ||
              (ROOT_PORT && phase==RESPOND && got_eios);
    assign block_tlp=in_l0 && (phase!=RUN || (ROOT_PORT && request_in));
    assign pm_valid=phase==REQUEST || phase==RESPOND;
    assign ack_only=phase==RESPOND;
    assign pm_type=ack_only ? PM_ACK : enter_l2 ? PM_L23 : PM_L1;
    assign enter_sleep=done || phase==SLEEP;

    always_ff @(posedge clk) begin
        if (!rst_n || !dl_active) begin
            phase<=RUN; idle_us<=0; enter_l2<=0;
        end else begin
            // Give the waking port time to send its request before another
            // PCI-PM entry. A D3hot configuration read can leave D3hot set.
            if (!in_l0 || !d3hot || tl_pending) idle_us<=0;
            else if (tick_us && idle_us<2) idle_us<=idle_us+1'b1;
            // Base 5.0 section 5.2. An interrupted initiator restarts the
            // handshake ahead of TLPs that were queued while it was blocked.
            if (!in_l0) phase<=!ROOT_PORT && phase!=RUN && !idle_reached ? RESUME : RUN;
            else if (phase==RESUME) phase<=outstanding ? DRAIN : REQUEST;
            else if (done) phase<=SLEEP;
            else case (phase)
                RUN: if (ROOT_PORT) begin
                    if (request_in) begin
                        enter_l2<=pm_rx_type==PM_L23;
                        phase<=DRAIN;
                    end
                end else if ((turn_off_seen ? turn_off_ack : d3hot && idle_us==2)
                              && !tl_pending && !transactions_pending && have_fc) begin
                    enter_l2<=turn_off_seen;
                    phase<=DRAIN;
                end
                DRAIN: if (!outstanding) phase<=ROOT_PORT ? RESPOND : REQUEST;
                default: ;
            endcase
        end
    end
endmodule
