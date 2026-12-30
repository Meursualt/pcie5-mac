// Base 5.0 sections 2.2.5, 2.2.9 and 2.3.1.1. Follow a read by its
// inclusive byte endpoints and exclusive DW end, independent of the DUT's
// remaining-count arithmetic. No assumption on host or memory progress.
module proof_completer #(parameter bit ROOT=0, DATA=0)(
    input logic clk, rst_n, dl_up, valid, high, tph,
    input logic [9:0] at_dw, size,
    input logic [3:0] first_mask, last_mask,
    input logic [2:0] mps, next_mps, tc,
    input logic [1:0] attr,
    input logic [9:0] tag,
    input logic [15:0] requester,
    input logic [32767:0] mem_rdata,
    input logic mem_np_ready, mem_rsp_valid, mem_abort, cpl_ready
);
    import pcie_tlp_pkg::*;
    localparam int T=4096*8+160;
    localparam logic [2:0] FREE=0, READ=1, WAIT_RSP=2, SEND=3, SHIFT=4;
    wire [10:0] words=size==0 ? 1024 : size;
    wire [10:0] limit=at_dw+words;
    wire [3:0] f=tph ? 15 : first_mask;
    wire [3:0] l=tph ? (words==1 ? 0 : 15) : last_mask;
    // Tables 2-8 and 2-39. A single DW may enable any subset.
    // In an aligned QW both masks may have holes. Else each mask
    // must touch its corresponding edge and contain no gaps.
    wire masks=words==1 ? l==0 : words==2 && !at_dw[0] ? f!=0 && l!=0 :
               (f==8 || f==12 || f==14 || f==15) && (l==1 || l==3 || l==7 || l==15);
    wire legal=masks && limit<=1024;
    wire [63:0] bar={31'd0,high,32'd0};
    logic [127:0] packet;
    always_comb begin
        packet=request_header(MRD,bar+{at_dw,2'd0},0,requester,0,tag[7:0],words,first_mask,last_mask);
        packet[15:11]={tag[9],tc,tag[8]};
        packet[21:20]=attr;
        packet[8]=tph;
    end
    wire [1:0] rx_ready, unsupported;
    wire [T-1:0] cpl;
    wire [10:0] mem_np_len, cpl_len;
    wire [63:0] mem_np_addr;
    wire [3:0] mem_np_first_be, mem_np_last_be;
    wire cpl_valid, mem_np_valid, mem_np_io, mem_np_write, mem_rsp_ready, malformed, aborted, completer_busy;
    pcie_completer #(.ROOT_PORT(ROOT),.MAX_PAYLOAD(4096)) dut(
        .clk,.rst_n,.dl_up,.np_oversize(1'b0),.bdf(16'h3400),.bar0(bar),.mps,.next_mps,.memory_enable(1'b1),
        .rx_np_upstream(ROOT),.rx_posted_cfg('0),
        .rx_valid({valid,1'b0}),.rx_ready,.rx_tlp({T'(packet),{T{1'b0}}}),
        .rx_len({high ? 11'd4 : 11'd3,11'd0}),.cfg_rdata('0),.mem_p_ready(1'b0),
        .mem_np_valid,.mem_np_ready,.mem_np_io,.mem_np_write,.mem_np_len,.mem_np_addr,
        .mem_np_first_be,.mem_np_last_be,.mem_rsp_valid,.mem_abort,.mem_rsp_ready,.mem_rdata,
        .cpl,.cpl_len,.cpl_valid,.cpl_ready,.malformed,.unsupported,
        .cfg_write(),.cfg_addr(),.cfg_be(),.cfg_wdata(),.cfg_target(),.mem_np_wdata(),
        .mem_p_valid(),.mem_p_addr(),.mem_p_len(),.mem_p_first_be(),.mem_p_last_be(),.mem_p_data(),
        .message_valid(),.message(),.poison(),.aborted,.completer_busy);

    // The control proof checks the state and the remaining shift. Compare
    // one payload transition from arbitrary old registers, including the
    // two padding DW above the 4 KiB returned by the application.
    if (DATA) begin : words_check
        logic live;
        logic [T-1:96] value;
        always_ff @(posedge clk) begin
            live<=rst_n && (mem_rsp_ready || mem_np_valid || cpl_valid || (dl_up && dut.repack));
            if (mem_rsp_ready && dl_up && !dut.drain && mem_rsp_valid) value<={64'b0,mem_rdata};
            else if (dut.repack && dut.completed>=32) value<={1024'b0,cpl[T-1:1120]};
            else if (dut.repack && dut.completed!=0) value<={32'b0,cpl[T-1:128]};
            else value<=cpl[T-1:96];
        end
        (* keep *) wire [T-1:96] expected=live ? value : '0;
        (* keep *) wire [T-1:96] actual=live ? cpl[T-1:96] : '0;
    end else begin
        logic started=0;
        logic [2:0] phase;
        // Track the application handshake separately from the PCIe tag.
        logic owed, prior_up;
        wire free_slot=phase==FREE && !owed;
        always_ff @(posedge clk) begin
            prior_up<=dl_up;
            if (!rst_n || (!ROOT && !dl_up)) owed<=0;
            else if (dl_up && phase==READ && mem_np_ready) owed<=1;
            else if (mem_rsp_valid) owed<=0;
        end
        logic [9:0] cursor;
        logic [10:0] end_dw;
        logic [3:0] first_be, last_be;
        logic [63:0] original;
        logic upper, failed;
        logic [2:0] saved_mps;
        // Absolute endpoints of the application read and its current packet.
        // fetched==0 denotes an application offer that has not yet been sampled.
        logic [10:0] fetched, packet_end, shift_left;
        wire [10:0] chunk_start={1'b0,cursor[9:5],5'd0};
        wire [10:0] cap=11'd32<<(ROOT ? mps : saved_mps);
        wire [10:0] boundary=chunk_start+cap;
        wire [10:0] stop=fetched!=0 ? fetched : end_dw<boundary ? end_dw : boundary;
        wire [10:0] pkt_limit=chunk_start+(11'd32<<next_mps);
        wire [10:0] next_end=ROOT && pkt_limit<fetched ? pkt_limit : fetched;
        wire [10:0] span=(phase==SEND ? packet_end : stop)-cursor;
        wire [3:0] end_mask=last_be==0 ? first_be : last_be;
        wire [1:0] skip=first_be[0] ? 0 : first_be[1] ? 1 : first_be[2] ? 2 : first_be[3] ? 3 : 0;
        wire [1:0] final_byte=end_mask[3] ? 3 : end_mask[2] ? 2 : end_mask[1] ? 1 : 0;
        wire [12:0] from_byte={cursor,skip};
        wire [12:0] to_byte={(end_dw-11'd1),final_byte};
        wire [12:0] remaining=to_byte-from_byte+1'b1;

        // Only the cover tracker requires a consecutive register history.
        // An accepted 4 KiB offer must provide both packets with no new read.
        logic [2:0] prior_mps;
        logic full_offer, cut_page;
        always_ff @(posedge clk) begin
            prior_mps<=next_mps;
            if (!rst_n || !dl_up || phase==FREE) begin
                full_offer<=0;
                cut_page<=0;
            end else if (phase==READ) begin
                full_offer<=mem_np_ready && cursor==0 && span==1024 && mps==5;
                cut_page<=0;
            end else begin
                full_offer<=full_offer && mps==prior_mps;
                if (phase==SEND && cpl_ready)
                    cut_page<=full_offer && cursor==0 && packet_end==32 && !failed;
            end
        end
        always_ff @(posedge clk) begin
            started<=1;
            if (!rst_n || !dl_up) phase<=FREE;
            else case (phase)
                FREE: if (!owed && valid && legal) begin
                    original<=packet[63:0]; upper<=high; saved_mps<=mps;
                    cursor<=at_dw; end_dw<=limit; first_be<=f; last_be<=l;
                    phase<=f==0 ? SEND : READ; failed<=0;
                    fetched<=0; packet_end<=limit;
                end
                READ: begin
                    fetched<=stop;
                    if (mem_np_ready) phase<=WAIT_RSP;
                end
                WAIT_RSP: if (mem_rsp_valid) begin
                    packet_end<=next_end;
                    failed<=mem_abort;
                    phase<=SEND;
                end
                SEND: if (cpl_ready) begin
                    if (failed || packet_end==end_dw) phase<=FREE;
                    else begin
                        cursor<=packet_end[9:0]; first_be<=15;
                        if (packet_end==fetched) begin
                            fetched<=0;
                            phase<=READ;
                        end else begin
                            shift_left<=span;
                            phase<=SHIFT;
                        end
                    end
                end
                SHIFT: if (shift_left==0) begin
                    packet_end<=next_end;
                    phase<=SEND;
                end else if (shift_left[10:5]!=0) begin
                    shift_left<=shift_left-32;
                end else begin
                    shift_left<=shift_left-1;
                end
            endcase
        end
        always_comb begin
            if (!started) assume(!rst_n);
            assume(mps<=5);
            if (ROOT) assume(next_mps<=5);
            if (started) begin
                assert(mem_rsp_ready==(owed && (ROOT || dl_up)));
                assert(aborted==(dl_up && phase==WAIT_RSP && mem_rsp_valid && mem_abort));
                assert(completer_busy==(phase!=FREE));
                assert(dut.drain==(ROOT && phase==FREE && owed));
                if (phase!=FREE || !ROOT) assert(owed==(phase==WAIT_RSP));
                if (!dl_up) assert(!rx_ready[1] && !mem_np_valid && !cpl_valid);
                if (ROOT) begin
                    cover(rst_n && prior_up && !dl_up && phase==WAIT_RSP && mem_rsp_valid && mem_abort);
                    cover(rst_n && !prior_up && dl_up && phase==FREE && owed && valid && legal && mem_rsp_valid);
                end
            end
            if (started && dl_up) begin
                assert(phase<=SHIFT);
                assert(rx_ready[1]==free_slot);
                assert(malformed==(free_slot && valid && !legal));
                assert(!unsupported);
                cover(malformed && masks);
                cover(malformed && !masks && limit<=1024);
                assert(mem_np_valid==(phase==READ));
                assert(cpl_valid==(phase==SEND));
                if (phase!=FREE) begin
                    assert(cursor<end_dw && end_dw<=1024 && saved_mps<=5);
                    assert(dut.original==original && original[4:0]==0 && original[19:18]==0);
                    assert(dut.left==end_dw-cursor);
                    if (!ROOT) assert(dut.capacity==cap);
                    assert(dut.address=={31'd0,upper,20'd0,cursor,2'd0});
                    assert(!dut.io && !dut.io_write);
                    assert(dut.first_be==first_be && dut.last_be==last_be);
                    assert(dut.lower==from_byte[6:0] && dut.remaining==remaining);
                    if (last_be==0) assert(cursor+11'd1==end_dw);
                    else if (cursor+11'd1==end_dw) assert(first_be==15);
                    assert(first_be!=0 || (phase==SEND && end_dw==cursor+11'd1));
                    assert(span>=1 && span<=1024 && remaining>=1 && remaining<=4096);
                    if (!ROOT) assert(span<=cap);
                    if (fetched==0) assert(phase==READ || first_be==0);
                    else begin
                        assert(cursor<fetched && fetched<=end_dw);
                        if (!ROOT) assert(fetched==(end_dw<boundary ? end_dw : boundary));
                    end
                    assert(dut.offered==(fetched==0 ? 0 : fetched-cursor));
                    if (phase!=SEND || first_be==0) assert(!failed);
                    if (phase==SEND && first_be==0) assert(cpl[127:96]==0);
                    if (phase==SHIFT) begin
                        // Only a packet smaller than its application fetch can shift.
                        // Its cut is at most 512 DW ahead (2048 B MPS).
                        assert(shift_left<=512 && shift_left[10:5]+6'(shift_left[4:0])<=46);
                        if (ROOT) cover(shift_left==511 && cursor==512 && fetched==1024);
                        assert(ROOT && dut.repack && cursor[4:0]==0 && first_be==15);
                        assert(dut.completed==shift_left && shift_left<=cursor);
                    end
                    if (phase==SEND) begin
                        assert(cursor<packet_end && packet_end<=stop);
                        if (packet_end<end_dw) assert(packet_end[4:0]==0);
                        if (packet_end<stop) assert(ROOT && span<=512);
                    end
                    if (stop<end_dw) assert(stop[4:0]==0);
                end
                if (phase==READ) begin
                    assert(!mem_np_io && !mem_np_write && mem_np_len==span);
                    assert(mem_np_addr=={31'd0,upper,20'd0,cursor,2'd0});
                    assert(mem_np_first_be==(span==1 && stop==end_dw && last_be!=0 ? last_be : first_be));
                    assert(mem_np_last_be==(span==1 ? 0 : stop<end_dw ? 15 : last_be));
                end
                if (phase==SEND) begin
                    // Witness the zero-byte read, an entire 4 KiB Completion,
                    // and an abort after a fragment of a full-page request.
                    if (ROOT) begin
                        cover(rst_n && cpl_ready && cut_page && full_offer && mps==prior_mps &&
                              packet_end==1024 && cursor==32);
                    end
                    cover(cpl_ready && first_be==0);
                    cover(cpl_ready && !failed && span==1024 && remaining==4096);
                    cover(cpl_ready && failed && {original[17:16],original[31:24]}==0 && cursor!=0);
                    assert(dut.completed==(failed || first_be==0 ? 0 : span));
                    assert(cpl[7:0]==(failed ? CPL : CPLD) && cpl_len==(failed ? 3 : 3+span));
                    assert({cpl[17:16],cpl[31:24]}==(failed ? 0 : span[9:0]));
                    assert(cpl[55:52]=={failed ? CA : SC,1'b0} && cpl[47:32]==16'h0034);
                    assert(cpl[15:11]==original[15:11] && cpl[21:20]==original[21:20]);
                    assert(cpl[87:64]==original[55:32] && cpl[94:88]==from_byte[6:0]);
                    assert({cpl[51:48],cpl[63:56]}==remaining[11:0]);
                end
            end
        end
    end
endmodule
