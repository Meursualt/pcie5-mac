// Base 5.0 section 3.6.2. The low bits of the 12-bit TLP sequence are
// the circular retry RAM address. An ACK advances the oldest live entry.
module pcie_replay #(
    parameter int TLP_W=1184, DEPTH=16, ND=1, PIPE_WIDTH=32
) (
    input  logic clk, rst_n, link_up, in_l0, extended_sync, symbol_step,
    input  logic [ND-1:0] dllp_valid,
    input  logic [32*ND-1:0] dllp,
    input  logic new_valid,
    input  logic [TLP_W-1:0] new_tlp,
    input  logic [10:0] new_len,
    output logic new_ready,
    input  logic grant, sent_tlp,
    output logic valid,
    output logic [TLP_W-1:0] packet,
    output logic [10:0] dwords,
    output logic [11:0] seq,
    output logic [31:0] lcrc,
    output logic replaying, outstanding, protocol_error, timeout, retrain
);
    import pcie_dl_pkg::*;
    localparam int A=$clog2(DEPTH);
    if (DEPTH<2 || DEPTH>1024 || (DEPTH & (DEPTH-1))!=0)
        initial $fatal(1,"Retry depth must be a power of two from 2 to 1024");
    logic [TLP_W+42:0] ram[0:DEPTH-1];
    logic [11:0] next_seq, acked, cursor, ack_d;
    logic [1:0] retries;
    logic [16:0] timer;
    logic timer_on, nak, invalid, wait_first, first_started, deferred;
    wire [11:0] used=next_seq-acked-1'b1;
    wire [11:0] live=next_seq-ack_d-1'b1;
    wire [11:0] offset=cursor-ack_d-1'b1;
    wire progress=ack_d!=acked;
    wire [16:0] limit=extended_sync ? 17'd90000 : 17'd27000;
    wire tick=symbol_step && in_l0 && timer_on;
    wire expired=tick && timer>=limit-17'(PIPE_WIDTH/8) && !progress;
    // Finish this pass in order. An advancing ACK supersedes a NAK
    // received during replay, even if the two arrive in different beats.
    wire requested=(nak || expired || (deferred && !progress)) && live!=0;
    wire start_retry=requested && !replaying;
    wire can_issue=link_up && in_l0 && !retrain && !start_retry;
    wire room=used<12'(DEPTH);
    wire accepted=grant && valid;
    wire fresh=accepted && !replaying;
    wire first_end=sent_tlp && wait_first && (first_started || (accepted && replaying));
    wire [31:0] new_crc;
    wire [11:0] read_seq=offset<live ? cursor : ack_d+1'b1;
    wire [TLP_W+42:0] saved=ram[read_seq[A-1:0]];
    assign valid=can_issue && (replaying ? live!=0 : new_valid && room);
    assign new_ready=can_issue && !replaying && room && grant;
    assign outstanding=used!=0;
    assign seq=replaying ? read_seq : next_seq;
    assign {lcrc,dwords,packet}=replaying ? saved : {new_crc,new_len,new_tlp};
    pcie_lcrc #(.TLP_W(TLP_W)) crc(.packet(new_tlp),.dwords(new_len),.seq(next_seq),.lcrc(new_crc));

    // Process all DLLPs in wire order; a later cumulative ACK can supersede
    // a NAK. A duplicate ACK is legal, but does not restart the timer.
    always @* begin : acknowledgments
        logic [31:0] p;
        logic [11:0] number, advance, available;
        ack_d=acked; nak=0; invalid=0;
        for (int i=0;i<ND;i++) begin
            p=dllp[32*i+:32];
            number={p[19:16],p[31:24]};
            advance=number-ack_d;
            available=next_seq-ack_d-1'b1;
            if (dllp_valid[i] && (p[7:0]==ACK || p[7:0]==NAK)) begin
                if (advance>available) invalid=1;
                else begin
                    ack_d=number;
                    if (advance!=0 || p[7:0]==NAK) nak=p[7:0]==NAK;
                end
            end
        end
    end
    always_ff @(posedge clk)
        if (fresh) ram[next_seq[A-1:0]]<={new_crc,new_len,new_tlp};
    always_ff @(posedge clk) begin
        if (!rst_n || !link_up) begin
            next_seq<=0; acked<=12'hfff; cursor<=0; retries<=0;
            timer<=0; timer_on<=0; replaying<=0; retrain<=0;
            wait_first<=0; first_started<=0; deferred<=0;
            protocol_error<=0; timeout<=0;
        end else begin
            protocol_error<=invalid;
            timeout<=expired;
            deferred<=replaying && requested;
            acked<=ack_d;
            if (fresh) next_seq<=next_seq+1'b1;
            if (progress) retries<=0;
            if (!in_l0) retrain<=0;
            if (start_retry) begin
                cursor<=ack_d+1'b1;
                replaying<=1;
                if (!progress) begin
                    retries<=retries+1'b1;
                    if (retries==3) retrain<=1;
                end
            end else if (replaying) begin
                if (accepted) cursor<=read_seq+1'b1;
                if (live==0 || (accepted && read_seq+12'd1==next_seq)) replaying<=0;
            end

            if (start_retry || (live==0 && !fresh)) begin
                wait_first<=start_retry; first_started<=0;
            end else if (first_end) wait_first<=0;
            else if (accepted && replaying) first_started<=1;

            if (start_retry || expired || (live==0 && !fresh)) begin
                timer<=0;
                timer_on<=0;
            end else if (progress || first_end || (sent_tlp && !timer_on && !wait_first)) begin
                timer<=0;
                timer_on<=1;
            end else if (tick) timer<=timer+17'(PIPE_WIDTH/8);
        end
    end
endmodule
