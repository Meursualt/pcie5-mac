// Functional properties for the receive side of Base 5.0 section 3.6.3.1.
// Every input, including the relative sequence numbers and output stalls,
// is free on each cycle following the initial synchronous reset.
module sequence_contract #(parameter int NT=4) (
    input logic clk, rst_n, link_up, receiver_error, ack_grant, merge_ack,
    input logic [NT-1:0] valid, corrupt,
    input logic [12*NT-1:0] seq
);
    import pcie_dl_pkg::*;
    wire [NT-1:0] accept;
    wire ack_valid, bad_tlp, duplicate, first_ack, duplicate_due;
    wire [31:0] ack_dllp;
    pcie_sequence_rx #(.NT(NT)) dut(.*);

    // Measure forward distance from the next unreceived packet.
    // A difference of 2048 belongs to the duplicate half of the ring.
    logic started=0;
    logic [11:0] received, cursor;
    logic gap, gap_after, ack, nak, report_bad, report_duplicate;
    logic [NT-1:0] deliver;
    logic acknowledge, reject, damaged, repeated, repeat_ack;
    always_comb begin : classify
        logic [11:0] ahead;
        cursor=received;
        gap_after=gap;
        deliver=0; damaged=0; repeated=0;
        // Track ordinary ACK, duplicate ACK and NAK requests separately.
        acknowledge=ack && !ack_grant;
        reject=nak && !ack_grant;
        for (int i=0;i<NT;i++) begin
            ahead=seq[12*i+:12]-cursor;
            if (link_up && valid[i]) begin
                if (!corrupt[i] && ahead==0) begin
                    deliver[i]=1;
                    cursor=cursor+1'b1;
                    gap_after=0;
                    acknowledge=1;
                    reject=0;
                end else if (!corrupt[i] && ahead[11]) begin
                    repeated=1;
                end else begin
                    damaged=damaged || corrupt[i] || !gap_after;
                    if (!gap_after) begin acknowledge=0; reject=1; end
                    gap_after=1;
                end
            end
        end
        if (receiver_error && !gap_after) begin
            acknowledge=0; reject=1; gap_after=1;
        end
    end

    wire include_batch=merge_ack && !nak && !damaged;
    always_ff @(posedge clk) begin
        started<=1;
        if (!rst_n || !link_up) begin
            received<=0; gap<=0; ack<=0; nak<=0; report_bad<=0; report_duplicate<=0; repeat_ack<=0;
        end else begin
            received<=cursor; gap<=gap_after;
            ack<=acknowledge && !(include_batch && ack_grant);
            nak<=reject; report_bad<=damaged; report_duplicate<=repeated;
            if (repeated && !(include_batch && ack_grant)) repeat_ack<=1;
            else if (ack_grant && !nak) repeat_ack<=0;
        end
    end

    wire [11:0] cumulative={ack_dllp[19:16],ack_dllp[31:24]};
    always_comb if (!started) assume(!rst_n);
    always_comb if (started) begin
        assert(accept==deliver);
        assert(cumulative==(include_batch ? cursor : received)-12'd1);
        assert(ack_valid==(ack || nak || repeat_ack));
        assert(ack_dllp[7:0]==(nak ? NAK : ACK));
        assert({ack_dllp[23:20],ack_dllp[15:8]}==0);
        assert(bad_tlp==report_bad);
        assert(duplicate==report_duplicate);
        assert(first_ack==(deliver[0] || (valid[0] && link_up && !corrupt[0] &&
                                          seq[11:0]-received>=12'd2048)));
        // Make the hidden "already signalled" state inductive even
        // after a NAK leaves the output and no other TLP has arrived.
        assert(dut.scheduled==gap);
        assert(duplicate_due==repeat_ack);
    end
endmodule

module proof_sequence (
    input logic clk, rst_n, link_up, receiver_error, ack_grant, merge_ack,
    input logic [3:0] valid, corrupt,
    input logic [47:0] seq
);
    for (genvar n=1;n<=4;n=n*2) begin
        sequence_contract #(.NT(n)) span(.*,.valid(valid[n-1:0]),
            .corrupt(corrupt[n-1:0]),.seq(seq[12*n-1:0]));
    end
endmodule
