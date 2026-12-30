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
    input  logic grant, sent_tlp, new_end,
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
    logic timer_on, nak, invalid, wait_first, first_started, deferred, replay_tail;
    // Measure the cursor and the end of the window from its original
    // head. The ACK batch retires [0,delta), even across sequence wrap.
    wire [11:0] oldest=acked+1'b1;
    wire [11:0] used=next_seq-oldest;
    wire [11:0] cursor_pos=cursor-oldest;
    wire [11:0] delta;
    wire [11:0] new_head=oldest+delta;
    wire empty=delta==used;
    wire one_left=delta==used-1'b1;
    wire progress=|delta;
    wire [16:0] limit=extended_sync ? 17'd90000 : 17'd27000;
    wire counting=in_l0 && timer_on;
    wire tick=counting && symbol_step;
    wire deadline=counting && timer>=limit-17'(PIPE_WIDTH/8) && !progress;
    wire expired=deadline && symbol_step;
    // A NAK can wait for the pass to finish or a later ACK to supersede
    // it. Expiry can wait only for the frame already on the wire (3.6.2.1).
    wire nak_due=(nak || (deferred && !progress)) && !empty;
    wire expiry_due=deadline && !empty && symbol_step;
    // A Nak during the final replay frame still waits for its last
    // Symbol. Without a retry request a new TLP can share that beat.
    wire start_retry=expiry_due || (nak_due && !replaying && !replay_tail);
    wire can_issue=link_up && in_l0 && !retrain && (replaying || !nak_due);
    wire room=used<12'(DEPTH);
    wire accepted=grant && valid;
    wire fresh=accepted && !replaying;
    // The newest original TLP can occupy a retry slot before its last
    // symbol. Only completed transmissions count for REPLAY_TIMER (3.6.2).
    logic unfinished;
    wire timed=empty ? fresh && new_end : !one_left || !unfinished || sent_tlp;
    wire first_end=sent_tlp && wait_first && (first_started || (accepted && replaying));
    wire [31:0] new_crc;
    wire keep_cursor=cursor_pos<used && cursor_pos>=delta;
    wire [11:0] read_seq=keep_cursor ? cursor : new_head;
    wire last_retry=keep_cursor ? cursor==next_seq-1'b1 : one_left;
    wire [TLP_W+42:0] saved=ram[read_seq[A-1:0]];
    // A symbol-step deadline vetoes an otherwise eligible transfer.
    assign valid=can_issue && (replaying ? !empty : new_valid && room) && !expiry_due;
    assign new_ready=can_issue && !replaying && room && grant && !expiry_due;
    assign outstanding=used!=0;
    assign seq=replaying ? read_seq : next_seq;
    assign {lcrc,dwords,packet}=replaying ? saved : {new_crc,new_len,new_tlp};
    pcie_lcrc #(.TLP_W(TLP_W)) crc(.packet(new_tlp),.dwords(new_len),.seq(next_seq),.lcrc(new_crc));

    // Use the original ACK as the common origin for this beat. A
    // later backwards step is an error, even across a sequence wrap.
    // Only the largest advance releases slots. A repeated ACK at the
    // same distance preserves a NAK.
    typedef struct packed {
        logic [11:0] low, high;
        logic nak, invalid;
    } ack_range;
    function automatic ack_range merge(input ack_range a, b);
        ack_range v;
        v.low=a.low<b.low ? a.low : b.low;
        v.high=a.high>b.high ? a.high : b.high;
        v.nak=(a.nak && a.high>=b.high) || (b.nak && b.high>=a.high);
        v.invalid=a.invalid || b.invalid || a.high>b.low;
        return v;
    endfunction
    localparam int N=1<<$clog2(ND);
    wire ack_range batch[1:2*N-1];
    for (genvar i=0;i<N;i++) begin : classify
        if (i<ND) begin
            wire [31:0] p=dllp[32*i+:32];
            wire control=dllp_valid[i] && (p[7:0]==ACK || p[7:0]==NAK);
            wire [11:0] advance={p[19:16],p[31:24]}-acked;
            wire keep=control && advance<=used;
            assign batch[N+i]={keep ? advance : 12'hfff,keep ? advance : 12'd0,
                               keep && p[7:0]==NAK,control && !keep};
        end else assign batch[N+i]={12'hfff,14'b0};
    end
    for (genvar i=1;i<N;i++) assign batch[i]=merge(batch[2*i],batch[2*i+1]);
    wire ack_range result=batch[1];
    assign delta=result.high;
    assign ack_d=acked+delta;
    assign nak=result.nak;
    assign invalid=result.invalid;
    always_ff @(posedge clk)
        if (fresh) ram[next_seq[A-1:0]]<={new_crc,new_len,new_tlp};
    always_ff @(posedge clk) begin
        if (!rst_n || !link_up) begin
            next_seq<=0; acked<=12'hfff; cursor<=0; retries<=0;
            timer<=0; timer_on<=0; replaying<=0; retrain<=0; unfinished<=0;
            wait_first<=0; first_started<=0; deferred<=0; replay_tail<=0;
            protocol_error<=0; timeout<=0;
        end else begin
            protocol_error<=invalid;
            // A NAK outside replay resets the timer even at its deadline (3.6.2.1).
            timeout<=expired && (!nak || replaying || replay_tail);
            deferred<=nak_due && !start_retry;
            if (start_retry || empty || accepted || sent_tlp)
                replay_tail<=accepted && replaying && !new_end && last_retry;
            acked<=ack_d;
            if (fresh) next_seq<=next_seq+1'b1;
            if (fresh || sent_tlp) unfinished<=fresh && !new_end;
            if (progress) retries<=0;
            if (!in_l0) retrain<=0;
            if (start_retry) begin
                cursor<=new_head;
                replaying<=1;
                if (!progress) begin
                    retries<=retries+1'b1;
                    if (retries==3) retrain<=1;
                end
            end else if (replaying) begin
                if (accepted) cursor<=read_seq+1'b1;
                if (empty || (accepted && last_retry)) replaying<=0;
            end

            if (start_retry || (empty && !fresh)) begin
                wait_first<=start_retry; first_started<=0;
            end else if (first_end) wait_first<=0;
            else if (accepted && replaying) first_started<=1;

            if (start_retry || !timed) begin
                timer<=0;
                timer_on<=0;
            end else if (progress || first_end || (sent_tlp && !timer_on && !wait_first)) begin
                timer<=0;
                timer_on<=1;
            end else if (tick) timer<=timer+17'(PIPE_WIDTH/8);
        end
    end
endmodule
