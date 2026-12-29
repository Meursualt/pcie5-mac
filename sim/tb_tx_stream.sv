// An independent byte queue checks the exact position of each frame and
// each K character, including a new frame behind the previous one's tail.
module tb_tx_stream #(parameter int W=32, PAYLOAD=128);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    localparam int B=16*W/8, COUNT=96, MAX_DW=PAYLOAD/4+5;
    bit clk, rst_n, legacy, step, valid, is_dllp, pause_req;
    bit [4:0] link_width;
    bit [32*MAX_DW-1:0] packet;
    bit [10:0] dwords;
    bit [11:0] seq;
    bit [31:0] lcrc;
    wire [B*8-1:0] data;
    wire [B-1:0] data_k;
    bit [3:0] block_offset;
    wire sent_tlp, new_end, busy, ready, paused;
    bit [9:0] stream[$];  // last TLP byte, K, data
    int count, overlaps, retired, endings, shared_eds;

    pcie_tx_framer #(.LANES(16),.PIPE_WIDTH(W),.MAX_PAYLOAD(PAYLOAD)) dut(
        .*,.dllp(packet[31:0]),.link_up(rst_n));

    task automatic offer(input int index);
        is_dllp=index%7==1 || index%7==2;
        seq=12'(index+4064);
        // Mix a maximum 4-DW header + payload + digest with short tails.
        dwords=11'(index%13==0 ? MAX_DW : 3+(index*7)%33);
        if (is_dllp) packet[31:0]=ack_packet(index[0],seq);
        else begin
            for (int j=0;j<dwords;j++) packet[32*j+:32]={seq,8'(j),~seq};
            lcrc=seq_crc(seq);
            for (int j=0;j<4*dwords;j++) lcrc=crc_byte(lcrc,packet[8*j+:8]);
            lcrc=~lcrc;
        end
    endtask
    task automatic append_frame;
        bit [31:0] header;
        bit [15:0] check;
        if (is_dllp) begin
            check=dllp_crc(packet[31:0]);
            if (legacy) stream.push_back({2'b01,SDP});
            else for (int j=0;j<2;j++) stream.push_back({2'b0,SDP_TOKEN[8*j+:8]});
            for (int j=0;j<4;j++) stream.push_back({2'b0,packet[8*j+:8]});
            for (int j=0;j<2;j++) stream.push_back({2'b0,check[8*j+:8]});
        end else begin
            if (legacy) begin
                stream.push_back({2'b01,STP});
                stream.push_back({6'b0,seq[11:8]});
                stream.push_back({2'b0,seq[7:0]});
            end else begin
                header=stp_token(dwords+2,seq);
                for (int j=0;j<4;j++) stream.push_back({2'b0,header[8*j+:8]});
            end
            for (int j=0;j<4*dwords;j++) stream.push_back({2'b0,packet[8*j+:8]});
            for (int j=0;j<4;j++) stream.push_back({!legacy && j==3,1'b0,lcrc[8*j+:8]});
        end
        if (legacy) stream.push_back({!is_dllp,1'b1,END_K});
    endtask
    task automatic run(input int n);
        bit [9:0] symbol;
        bit done, accepted;
        int index, span, beats, sent, occupied, pause_left, room;
        link_width=n; span=n*W/8;
        index=0; beats=0; sent=0; offer(index);
        block_offset=0; pause_left=0;
        while (index<COUNT || stream.size()!=0 || pause_left!=0) begin
            // Withhold a candidate at some tails. It must not affect
            // the old frame's END, padding or pause completion.
            valid=index<COUNT && beats%13!=3;
            step=beats%11!=5;
            if (pause_left==0 && beats%17==7 && stream.size()!=0) begin
                // Finish the current packet, then reserve the last DW of
                // a block with enough space for the complete EDS token.
                pause_left=legacy ? ((stream.size()+span-1)/span)*span : stream.size();
                if (!legacy) begin
                    room=16*n-(block_offset*n+pause_left)%(16*n);
                    pause_left+=room<4 ? room+16*n : room;
                end
            end
            pause_req=pause_left!=0;
            #1;
            if (busy!==(stream.size()!=0) || ready!==(step && !pause_req && stream.size()<span))
                $fatal(1,"x%0d start at beat %0d, queued %0d",n,beats,stream.size());
            accepted=ready && valid;
            if (accepted) begin
                if (stream.size()!=0) overlaps++;
                if (!is_dllp) sent++;
                append_frame(); index++; count++;
            end
            done=0; occupied=stream.size();
            if (paused!==(step && (legacy ? occupied<=span : pause_left==span)))
                $fatal(1,"x%0d pause beat %0d",n,beats);
            if (step) for (int j=0;j<span;j++) begin
                if (stream.size()!=0) symbol=stream.pop_front();
                else if (!legacy && pause_req && pause_left-j<=4)
                    symbol={2'b0,EDS_TOKEN[8*(4-pause_left+j)+:8]};
                else symbol=legacy && j-j%n<occupied ? {2'b01,PAD} : 0;
                if ({data_k[j],data[8*j+:8]}!==symbol[8:0])
                    $fatal(1,"x%0d legacy %0d beat %0d byte %0d",n,legacy,beats,j);
                if (symbol[9]) begin done=1; retired++; sent--; end
            end
            if (new_end!==(accepted && !is_dllp && occupied<=span))
                $fatal(1,"x%0d new TLP end at beat %0d",n,beats);
            if (sent_tlp!==done) $fatal(1,"x%0d retirement beat %0d",n,beats);
            if (paused && !legacy) begin
                endings++;
                if (sent_tlp) shared_eds++;
            end
            clk=1; #1; clk=0;
            if (step) begin
                block_offset+=W/8;
                if (pause_req) pause_left-=span;
            end
            if (accepted && index<COUNT) offer(index);
            beats++;
        end
        if (sent!=0) $fatal(1,"unfinished TLPs");
    endtask

    initial begin
        #1; clk=1; #1; clk=0; rst_n=1;
        for (int mode=0;mode<2;mode++) begin
            legacy=mode;
            for (int n=1;n<=16;n*=2) run(n);
        end
        if (!overlaps || !endings) $fatal(1,"missing shared beats or EDS");
        $display("PASS W%0d MPS %0d x1..16 legacy and block: %0d frames, %0d TLPs, %0d shared beats, %0d EDS, %0d with TLP tail",
                 W,PAYLOAD,count,retired,overlaps,endings,shared_eds);
        $finish;
    end
endmodule
