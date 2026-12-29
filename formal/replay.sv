// Base 5.0 section 3.6.2. Check admission, cumulative Ack/Nak purge
// and replay data with four retry slots and eight incoming DLLPs per beat.
module proof_replay #(parameter int WIDTH=32) (
    input logic clk, rst_n, link_up, in_l0, extended_sync, symbol_step,
    input logic [7:0] dllp_valid,
    input logic [255:0] dllp,
    input logic new_valid, grant, sent_tlp, new_end,
    input logic [1183:0] new_tlp,
    input logic [10:0] new_len,
    input logic [1:0] watch_slot
);
    import pcie_dl_pkg::*;
    wire new_ready, valid, replaying, outstanding, protocol_error, timeout, retrain;
    wire [1183:0] packet;
    wire [10:0] dwords;
    wire [11:0] seq;
    wire [31:0] lcrc;
    pcie_replay #(.DEPTH(4),.ND(8),.PIPE_WIDTH(WIDTH)) dut(.*);

    // Count backwards from the last issue. The number of packets newer
    // than an Ack/Nak may shrink within a beat, but must never grow.
    logic started=0, invalid, expected_error, nak;
    logic retry_again, restart_due, last_in_flight;
    logic [11:0] todo;
    logic [11:0] issued, level, left, finished;
    always_comb begin
        logic [11:0] newer;
        left=level; invalid=0; nak=0;
        for (int i=0;i<8;i++) begin
            newer=issued-12'd1-{dllp[32*i+16+:4],dllp[32*i+24+:8]};
            if (dllp_valid[i] && (dllp[32*i+:8]==ACK || dllp[32*i+:8]==NAK)) begin
                if (newer>left) invalid=1;
                else begin
                    if (newer<left) nak=0;
                    if (dllp[32*i+:8]==NAK) nak=1;
                    left=newer;
                end
            end
        end
    end

    // An arbitrary slot chosen at reset stands for every location.
    // Keep the exact image presented to the framer on first acceptance.
    logic [1:0] watched;
    logic [1226:0] saved;
    wire issue=new_valid && new_ready;
    wire [11:0] head=issued-level;
    wire [1:0] distance=watched-head[1:0];
    // Count eligible symbol times continuously. A timestamp at the
    // reference event gives the age without starting or stopping a counter.
    localparam int STEP=WIDTH/8;
    localparam logic [1:0] RUN=0, AWAIT_HEAD=1, AWAIT_TAIL=2;
    logic [16:0] stamp, origin;
    logic [1:0] phase;
    logic armed, elapsed_pulse;
    wire [16:0] age=stamp-origin;
    wire tick=symbol_step && in_l0;
    wire [16:0] after_tick=stamp+(tick ? 17'(STEP) : 0);
    wire advanced=left<level;
    wire expired=armed && tick && !advanced &&
                 18'(age)+STEP>=(extended_sync ? 90000 : 27000);
    wire request=(nak || expired || (retry_again && !advanced)) && left!=0;
    wire [11:0] remaining=todo<left ? todo : left;
    wire [11:0] from_cursor=issued-dut.cursor;
    // Each replay without progress consumes one position. The fourth
    // requires leaving L0 before the held replay can start on the wire.
    logic [3:0] attempts;
    logic recover;
    wire in_pass=todo!=0 || last_in_flight;
    wire begin_retry=request && (!in_pass || expired);
    wire sending=link_up && in_l0 && !recover;
    wire admit=sending && todo==0 && !request && level<4;
    // An advancing ACK leaves an older complete original, or the
    // current frame must finish before it can be timed.
    wire waiting=finished>level-left || (left!=0 ? sent_tlp : issue && new_end);
    wire retry_accepted=sending && !begin_retry && remaining!=0 && grant;
    wire replay_tail=sent_tlp && (phase==AWAIT_TAIL || (phase==AWAIT_HEAD && retry_accepted));
    always_ff @(posedge clk) begin
        if (!rst_n || !link_up) begin
            stamp<=0; origin<=0; armed<=0; elapsed_pulse<=0; phase<=RUN;
            attempts<=1; recover<=0;
        end else begin
            stamp<=after_tick;
            elapsed_pulse<=expired && (!nak || in_pass);
            if (advanced) attempts<=1;
            else if (begin_retry) attempts<={attempts[2:0],attempts[3]};
            recover<=(begin_retry && !advanced && attempts[3]) || (recover && in_l0);
            if (begin_retry) phase<=AWAIT_HEAD;
            else if ((left==0 && !issue) || replay_tail) phase<=RUN;
            else if (phase==AWAIT_HEAD && retry_accepted) phase<=AWAIT_TAIL;
            if (!waiting || expired || begin_retry) armed<=0;
            else if (advanced || replay_tail || (!armed && phase==RUN && sent_tlp)) begin
                armed<=1; origin<=after_tick;
            end
        end
    end
    always_ff @(posedge clk) begin
        started<=1;
        // An advancing ACK that leaves an already complete prefix
        // restarts the timer even if a later TLP is still streaming.
        restart_due<=rst_n && link_up && !replaying && !nak && left<level &&
                     finished>level-left;
        if (!rst_n || !link_up) begin
            issued<=0; level<=0; finished<=0; expected_error<=0; watched<=watch_slot;
            todo<=0; retry_again<=0; last_in_flight<=0;
        end else begin
            issued<=issued+12'(issue);
            level<=left+12'(issue);
            // Count fully transmitted originals independently. A new
            // start means that every earlier TLP has reached its tail.
            if (issue) finished<=left+12'(new_end);
            else if (sent_tlp) finished<=left;
            else finished<=finished>level-left ? finished-(level-left) : 0;
            expected_error<=invalid;
            retry_again<=in_pass && request && !expired;
            last_in_flight<=!begin_retry && left!=0 &&
                ((last_in_flight && !sent_tlp && !issue) || (retry_accepted && remaining==1 && !new_end));
            todo<=begin_retry ? left : remaining-12'(retry_accepted);
            if (issue && issued[1:0]==watched) saved<={lcrc,dwords,packet};
        end
    end
    always_comb if (!started) assume(!rst_n);
    always_comb if (started) begin
        assert(level<=4);
        assert(finished<=level && level-finished<=1);
        if (level!=0) assert(dut.unfinished==(finished!=level));
        if (finished==0) assert(!dut.timer_on && dut.timer==0);
        assert(phase<=AWAIT_TAIL && dut.wait_first==(phase!=RUN));
        if (phase!=RUN) assert(dut.first_started==(phase==AWAIT_TAIL));
        assert(armed==dut.timer_on && timeout==elapsed_pulse);
        // Even mid-pass, expiry restarts from the oldest live entry.
        if (timeout) assert(dut.cursor==head && dut.wait_first && !dut.deferred && !armed);
        assert(dut.timer<90000 && dut.timer==(armed ? age : 0));
        assert(dut.expired==expired);
        assert(attempts==(4'b0001 << dut.retries));
        assert(retrain==recover);
        cover(rst_n && link_up && in_l0 && recover && replaying && outstanding && grant);
        if (restart_due) assert(dut.timer_on && dut.timer==0);
        cover(rst_n && link_up && !replaying && !nak && level>=2 && left==1 &&
              finished==level-1 && !sent_tlp);
        cover(rst_n && link_up && restart_due && dut.unfinished);
        assert(outstanding==(level!=0));
        assert(protocol_error==expected_error);
        assert(dut.next_seq==issued && dut.acked==head-12'd1);
        if (12'(distance)<level) assert(dut.ram[watched]==saved);
        assert(replaying==(todo!=0) && dut.replay_tail==last_in_flight);
        assert(!last_in_flight || (todo==0 && level!=0 && from_cursor==0));
        cover(rst_n && link_up && in_l0 && last_in_flight && nak && !advanced && !expired && !sent_tlp);
        cover(rst_n && link_up && in_l0 && last_in_flight && sent_tlp && issue);
        cover(rst_n && link_up && in_l0 && last_in_flight && sent_tlp &&
              retry_again && advanced && left!=0 && !nak && issue);
        assert(dut.deferred==retry_again);
        assert(new_ready==(admit && grant));
        assert(valid==(replaying ? (sending && !begin_retry && remaining!=0) : (admit && new_valid)));
        if (replaying) begin
            // A stall keeps the cursor in place. An advancing Ack may
            // shorten the pass beyond it, including the current output.
            assert(todo==(from_cursor<level ? from_cursor : level));
            if (valid) begin
                assert(seq==issued-remaining);
                if (seq[1:0]==watched) assert({lcrc,dwords,packet}==saved);
            end
        end else if (valid) begin
            assert(seq==issued && packet==new_tlp && dwords==new_len);
        end
    end
endmodule
