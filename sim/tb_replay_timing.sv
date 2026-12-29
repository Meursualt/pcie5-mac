// Measure from the wire end of the oldest unacknowledged TLP to its
// replay STP. A late ACK for the preceding write may overlap that TLP.
module tb_replay_timing #(parameter int N=1);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int T=8*(4096+20), FIRST_DW=N==1 ? 4 : N;
    localparam int HEAD=N==1 ? 0 : 8, TAIL=(HEAD+4119)/N;
    bit clk, rst_n, extended_sync, new_valid, dllp_valid;
    bit [31:0] dllp;
    bit [T-1:0] new_tlp;
    bit [10:0] new_len;
    wire new_ready, valid, replaying, outstanding, protocol_error, timeout, retrain;
    wire [T-1:0] packet;
    wire [10:0] dwords;
    wire [11:0] seq;
    wire [31:0] lcrc;
    wire [32*N-1:0] data;
    wire [4*N-1:0] data_k;
    wire sent_tlp, new_end, ready, busy;
    wire offer=!replaying || !busy;
    wire grant=ready && offer;
    always #5 clk=!clk;

    pcie_replay #(.TLP_W(T),.DEPTH(4)) tx(
        .*,.link_up(rst_n),.in_l0(rst_n),.symbol_step(rst_n));
    pcie_tx_framer #(.LANES(N),.MAX_PAYLOAD(4096)) frame(
        .clk,.rst_n,.link_up(rst_n),.legacy(1'b1),.link_width(5'(N)),
        .valid(valid && offer),.is_dllp(1'b0),.packet,.dllp(32'd0),.dwords,.seq,.lcrc,
        .ready,.sent_tlp,.new_end,.busy,.step(rst_n),.pause_req(1'b0),.block_offset(4'd0),
        .paused(),.data,.data_k);
    int cycles, last_end, expirations;
    always @(posedge clk) begin
        cycles<=cycles+1;
        for (int j=0;j<4*N;j++)
            if (data_k[j] && data[8*j+:8]==END_K) last_end<=4*cycles+j/N;
        if (timeout) expirations<=expirations+1;
        if (protocol_error || retrain) $fatal(1,"unexpected replay error");
    end
    task automatic acknowledge(input int id);
        dllp_valid=1; dllp=ack_packet(0,12'(id));
        @(negedge clk); dllp_valid=0;
    endtask
    int first;
    task automatic measure(input int offset);
        int reference, elapsed, start;
        // At x8 and x16 the old write leaves eight bytes for the next
        // beat. Put the new STP immediately after its END.
        new_tlp=T'(request_header(MWR,0,0,16'h0100,0,0,FIRST_DW-3,15,N==1 ? 0 : 15));
        new_len=FIRST_DW; new_valid=1;
        @(negedge clk); new_valid=0;
        if (N==1) begin wait (!busy); @(negedge clk); end
        start=cycles*4;
        new_tlp={32'b0,{1024{32'ha5b67812}},request_header(MWR,64'h100000000,0,16'h0100,0,0,1024,15,15)};
        new_len=1028; new_valid=1;
        fork
            begin
                repeat(offset) @(negedge clk);
                reference=cycles*4+3;
                acknowledge(first);
            end
            begin
                #1;
                if (!new_ready || !data_k[HEAD] || data[8*HEAD+:8]!==STP) $fatal(1,"4 KiB start");
                if (N>1 && (!sent_tlp || new_end))
                    $fatal(1,"old tail did not share a beat with the new head");
                @(negedge clk); new_valid=0;
                wait (!busy); @(negedge clk);
            end
        join
        if (last_end!=start+TAIL) $fatal(1,"4 KiB end");
        if (last_end>reference) reference=last_end;
        // Count from the last symbol of the later event to the replay STP.
        do @(posedge clk); while (!(grant && valid && replaying));
        elapsed=cycles*4-reference;
        if (!data_k[0] || data[7:0]!=STP || seq!=12'(first+1) ||
            packet!==new_tlp || !timeout || elapsed!=(extended_sync ? 90000 : 27000)+4-reference%4)
            $fatal(1,"ACK offset %0d, replay after %0d symbol times",offset,elapsed);
        @(negedge clk); wait(!busy); @(negedge clk);
        acknowledge(first+1);
        if (outstanding || replaying) $fatal(1,"unretired write");
        first+=2;
        $display("PASS x%0d ACK offset %0d, replay after %0d symbol times",N,offset,elapsed);
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        if (N==1) measure(0);
        measure(1);
        measure(TAIL/8);
        measure(TAIL/4);
        measure(TAIL/4+7);
        extended_sync=1; measure(N==1 ? 0 : 1);
        if (expirations!=(N==1 ? 6 : 5)) $fatal(1,"timeout pulses %0d",expirations);
        $finish;
    end
    initial #900000 $fatal(1,"replay stalled");
endmodule
