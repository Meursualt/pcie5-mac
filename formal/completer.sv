// Base 5.0 sections 2.2.5, 2.2.9 and 2.3.1.1. Follow a read by its
// inclusive byte endpoints and exclusive DW end, independent of the DUT's
// remaining-count arithmetic. No assumption on host or memory progress.
module proof_completer(
    input logic clk, rst_n, dl_up, valid, high, tph,
    input logic [9:0] at_dw, size,
    input logic [3:0] first_mask, last_mask,
    input logic [2:0] mps, tc,
    input logic [1:0] attr,
    input logic [9:0] tag,
    input logic [15:0] requester,
    input logic mem_np_ready, mem_rsp_valid, mem_abort, cpl_ready
);
    import pcie_tlp_pkg::*;
    localparam int T=4096*8+160;
    localparam logic [1:0] FREE=0, READ=1, WAIT_RSP=2, SEND=3;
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
    wire cpl_valid, mem_np_valid, mem_np_io, mem_np_write, mem_rsp_ready, malformed;
    pcie_completer #(.MAX_PAYLOAD(4096)) dut(
        .clk,.rst_n,.dl_up,.np_oversize(1'b0),.bdf(16'h3400),.bar0(bar),.mps,.memory_enable(1'b1),
        .bus_master(1'b0),.io_enable(1'b0),.isa_enable(1'b0),.io_base('0),.io_limit('0),
        .mem_window('0),.pref_window('0),.pref_upper_base('0),.pref_upper_limit('0),
        .rx_valid({valid,1'b0}),.rx_ready,.rx_tlp({T'(packet),{T{1'b0}}}),
        .rx_len({high ? 11'd4 : 11'd3,11'd0}),.cfg_rdata('0),.mem_p_ready(1'b0),
        .mem_np_valid,.mem_np_ready,.mem_np_io,.mem_np_write,.mem_np_len,.mem_np_addr,
        .mem_np_first_be,.mem_np_last_be,.mem_rsp_valid,.mem_abort,.mem_rsp_ready,.mem_rdata('0),
        .cpl,.cpl_len,.cpl_valid,.cpl_ready,.malformed,.unsupported,
        .cfg_write(),.cfg_addr(),.cfg_be(),.cfg_wdata(),.cfg_target(),.mem_np_wdata(),
        .mem_p_valid(),.mem_p_addr(),.mem_p_len(),.mem_p_first_be(),.mem_p_last_be(),.mem_p_data(),
        .message_valid(),.message(),.poison(),.aborted(),.completer_busy());

    logic started=0;
    logic [1:0] phase;
    logic [9:0] cursor;
    logic [10:0] end_dw;
    logic [3:0] first_be, last_be;
    logic [63:0] original;
    logic upper, failed;
    logic [2:0] saved_mps;
    wire [10:0] cap=11'd32<<saved_mps;
    wire [10:0] boundary={cursor[9:5],5'd0}+cap;
    wire [10:0] stop=end_dw<boundary ? end_dw : boundary;
    wire [10:0] span=stop-cursor;
    wire [3:0] end_mask=last_be==0 ? first_be : last_be;
    wire [1:0] skip=first_be[0] ? 0 : first_be[1] ? 1 : first_be[2] ? 2 : first_be[3] ? 3 : 0;
    wire [1:0] final_byte=end_mask[3] ? 3 : end_mask[2] ? 2 : end_mask[1] ? 1 : 0;
    wire [12:0] from_byte={cursor,skip};
    wire [12:0] to_byte={(end_dw-11'd1),final_byte};
    wire [12:0] remaining=to_byte-from_byte+1'b1;

    always_ff @(posedge clk) begin
        started<=1;
        if (!rst_n || !dl_up) phase<=FREE;
        else case (phase)
            FREE: if (valid && legal) begin
                original<=packet[63:0]; upper<=high; saved_mps<=mps;
                cursor<=at_dw; end_dw<=limit; first_be<=f; last_be<=l;
                phase<=f==0 ? SEND : READ; failed<=0;
            end
            READ: if (mem_np_ready) phase<=WAIT_RSP;
            WAIT_RSP: if (mem_rsp_valid) begin failed<=mem_abort; phase<=SEND; end
            SEND: if (cpl_ready) begin
                if (failed || stop==end_dw) phase<=FREE;
                else begin phase<=READ; cursor<=stop[9:0]; first_be<=15; end
            end
        endcase
    end
    always_comb begin
        if (!started) assume(!rst_n);
        if (valid) assume(mps<=5);
        if (started && dl_up) begin
            assert(rx_ready[1]==(phase==FREE));
            assert(malformed==(phase==FREE && valid && !legal));
            assert(!unsupported);
            cover(malformed && masks);
            cover(malformed && !masks && limit<=1024);
            assert(mem_np_valid==(phase==READ));
            assert(mem_rsp_ready==(phase==WAIT_RSP));
            assert(cpl_valid==(phase==SEND));
            if (phase!=FREE) begin
                assert(cursor<end_dw && end_dw<=1024 && saved_mps<=5);
                assert(dut.original==original && original[4:0]==0);
                assert(dut.left==end_dw-cursor && dut.capacity==cap);
                assert(dut.address=={31'd0,upper,20'd0,cursor,2'd0});
                assert(!dut.io && !dut.io_write);
                assert(dut.first_be==first_be && dut.last_be==last_be);
                assert(dut.lower==from_byte[6:0] && dut.remaining==remaining);
                if (last_be==0) assert(cursor+11'd1==end_dw);
                else if (cursor+11'd1==end_dw) assert(first_be==15);
                assert(first_be!=0 || (phase==SEND && end_dw==cursor+11'd1));
                assert(span>=1 && span<=cap && remaining>=1 && remaining<=4096);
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
endmodule
