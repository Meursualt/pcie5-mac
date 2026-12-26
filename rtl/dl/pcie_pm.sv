// PCI-PM transition handshake. The upstream-facing component finishes the
// PMCSR Completion / PME_TO_Ack before requesting electrical idle.
module pcie_pm #(
    parameter bit ROOT_PORT=0
) (
    input  logic clk, rst_n, dl_active, in_l0, d3hot, turn_off_seen, turn_off_ack,
    input  logic outstanding, transactions_pending, tl_pending, have_fc,
    input  logic pm_received, got_eios,
    input  logic [7:0] pm_rx_type,
    output logic block_tlp, pm_valid, ack_only, enter_sleep, enter_l2,
    output logic [7:0] pm_type
);
    import pcie_dl_pkg::*;
    localparam logic [2:0] RUN=0, DRAIN=1, REQUEST=2, RESPOND=3, SLEEP=4;
    logic [2:0] phase;
    logic d3_q, need_l1;
    wire request_in=pm_received && (pm_rx_type==PM_L1 || pm_rx_type==PM_L23);
    wire done=(!ROOT_PORT && phase==REQUEST && pm_received && pm_rx_type==PM_ACK) ||
              (ROOT_PORT && phase==RESPOND && got_eios);
    assign block_tlp=phase!=RUN;
    assign pm_valid=phase==REQUEST || phase==RESPOND;
    assign ack_only=phase==RESPOND;
    assign pm_type=ack_only ? PM_ACK : enter_l2 ? PM_L23 : PM_L1;
    assign enter_sleep=done || phase==SLEEP;

    always_ff @(posedge clk) begin
        if (!rst_n || !dl_active) begin
            phase<=RUN; d3_q<=0; need_l1<=0; enter_l2<=0;
        end else begin
            d3_q<=d3hot;
            if (d3hot && !d3_q && !ROOT_PORT) need_l1<=1;
            if (!d3hot) need_l1<=0;
            if (!in_l0) phase<=RUN;
            else if (done) phase<=SLEEP;
            else case (phase)
                RUN: if (ROOT_PORT) begin
                    if (request_in) begin
                        enter_l2<=pm_rx_type==PM_L23;
                        phase<=DRAIN;
                    end
                end else if ((turn_off_seen && turn_off_ack || need_l1 && !turn_off_seen)
                              && !tl_pending && !transactions_pending && have_fc) begin
                    enter_l2<=turn_off_seen;
                    need_l1<=0;
                    phase<=DRAIN;
                end
                DRAIN: if (!outstanding) phase<=ROOT_PORT ? RESPOND : REQUEST;
                default: ;
            endcase
        end
    end
endmodule
