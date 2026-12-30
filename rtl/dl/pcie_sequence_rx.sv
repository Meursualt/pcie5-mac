// In-order delivery. A cumulative ACK is scheduled as soon as a TLP
// is accepted; several completions on one PIPE beat share one response.
module pcie_sequence_rx #(
    parameter int NT=1
) (
    input  logic clk, rst_n, link_up, receiver_error, ack_grant, merge_ack,
    input  logic [NT-1:0] valid, corrupt,
    input  logic [NT*12-1:0] seq,
    output logic [NT-1:0] accept,
    output logic ack_valid, bad_tlp, duplicate, first_ack, duplicate_due,
    output logic [31:0] ack_dllp
);
    import pcie_dl_pkg::*;
    logic [11:0] expected, next;
    logic need_nak, pending, scheduled, scheduled_d;
    logic send_nak, invalid, repeated;
    // Fold the clean batch into a queued Ack, or grant it directly
    // when the arbiter can serve this beat without waiting.
    wire merge=merge_ack && !send_nak && !invalid;
    wire covered=merge && ack_grant;
    assign ack_dllp=ack_packet(send_nak,(merge ? next : expected)-1'b1);

    always @* begin : check_seq
        logic [11:0] distance;
        accept=0; first_ack=0; invalid=0; repeated=0;
        next=expected;
        pending=ack_valid && !ack_grant;
        need_nak=pending && send_nak;
        // A NAK gets priority but does not retire a duplicate's ACK.
        if (send_nak && duplicate_due) pending=1;
        scheduled_d=scheduled;
        for (int i=0;i<NT;i++) begin
            distance=next-seq[i*12+:12];
            if (valid[i] && link_up) begin
                if (corrupt[i] || distance>2048) begin
                    // Report a missing sequence once per gap. A separate
                    // LCRC fault is reportable even while a NAK is pending.
                    if (corrupt[i] || !scheduled_d) invalid=1;
                    if (!scheduled_d) begin
                        pending=1;
                        need_nak=1;
                        scheduled_d=1;
                    end
                end else begin
                    if (i==0) first_ack=1;
                    pending=1;
                    if (distance!=0) repeated=1;
                    else begin
                        accept[i]=1;
                        next=next+1'b1;
                        need_nak=0;
                        scheduled_d=0;
                    end
                end
            end
        end
        if (receiver_error && !scheduled_d) begin
            pending=1; need_nak=1; scheduled_d=1;
        end
    end
    always_ff @(posedge clk) begin
        if (!rst_n || !link_up) begin
            expected<=0; ack_valid<=0; send_nak<=0; scheduled<=0;
            bad_tlp<=0; duplicate<=0; duplicate_due<=0;
        end else begin
            expected<=next; send_nak<=need_nak; scheduled<=scheduled_d;
            // A later interruption can still require a Nak for the
            // TLP following the batch covered by this Ack.
            ack_valid<=need_nak || (pending && !covered);
            bad_tlp<=invalid; duplicate<=repeated;
            duplicate_due<=(repeated && !covered) || (duplicate_due && (send_nak || !ack_grant));
        end
    end
endmodule
