// Keep every completed frame before the first framing violation, even
// if good and bad packets occupy a single beat. Ignore the rest until clear.
module tb_framer_cut #(parameter int W=32, MAX_PAYLOAD=128);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    localparam int N=16, B=N*W/8, NT=(B+19)/20, ND=B/8;
    localparam int T=8*(MAX_PAYLOAD+20);
    bit clk, rst_n, clear, legacy, valid, block_start, os_boundary;
    bit [4:0] link_width;
    bit [8*B-1:0] data;
    bit [B-1:0] data_k;
    wire [NT-1:0] tlp_valid, bad_tlp;
    wire [NT*12-1:0] seq;
    wire [NT*11-1:0] dwords;
    wire [NT*T-1:0] tlp;
    wire [ND-1:0] dllp_valid;
    wire [ND*32-1:0] dllp;
    wire [N-1:0] framing_lane;
    wire bad_dllp, framing_error, stream_end, interrupted_tlp, receiving_tlp;
    pcie_rx_framer #(.LANES(N),.PIPE_WIDTH(W),.MAX_PAYLOAD(MAX_PAYLOAD)) dut(.*,.expect_os(),.near_end());
    bit [8:0] symbols[0:639];
    bit [11:0] number;
    int size, span, scenarios, faults, seen, controls, packets;

    task automatic put(input bit [7:0] v, input bit k=0);
        symbols[size++]={k,v};
    endtask
    task automatic put_dw(input bit [31:0] v);
        for (int i=0;i<4;i++) put(v[8*i+:8]);
    endtask
    // A valid-looking framing token inside the payload is ordinary data.
    function automatic bit [7:0] content(input int seqno, offset, dw);
        bit [31:0] token;
        if (offset<12) begin
            case (offset/4)
                0: token=dw==3 ? 32'h01000000 : {8'(dw-3),16'b0,8'h40};
                1: token={dw>4 ? 8'hff : 8'h0f,seqno[7:0],16'h0002};
                2: token=32'h00000010;
            endcase
            return token[8*(offset%4)+:8];
        end
        case ((offset/4)%5)
            0: token=32'hc0c0c0c0;
            1: token=EDS_TOKEN;
            2: token=stp_token(5,12'h413);
            3: token={16'h1234,SDP_TOKEN};
            4: token={END_K,STP,EDB,SDP};
        endcase
        return token[8*(offset%4)+:8];
    endfunction
    task automatic packet(input int dw, input bit cancel=0, input int cut=0);
        bit [31:0] crc;
        bit [7:0] octet;
        if (legacy) begin put(STP,1); put(number[11:8]); put(number[7:0]); end
        else put_dw(stp_token(dw+2,number));
        crc=seq_crc(number);
        for (int i=0;i<4*dw-cut;i++) begin
            octet=content(number,i,dw);
            crc=crc_byte(crc,octet);
            put(octet);
        end
        put_dw(cancel ? crc : ~crc);
        if (legacy) put(cancel ? EDB : END_K,1);
        else if (cancel) put_dw(32'hc0c0c0c0);
        if (!cancel) number++;
    endtask
    task automatic ack(input int n=0);
        bit [31:0] v;
        bit [15:0] crc;
        v=ack_packet(0,12'(12'hdb2+n));
        crc=dllp_crc(v);
        if (legacy) put(SDP,1);
        else begin put(8'hf0); put(8'hac); end
        put_dw(v); put(crc[7:0]); put(crc[15:8]);
        if (legacy) put(END_K,1);
    endtask

    task automatic tick;
        #1; clk=1; #1; clk=0; #1;
    endtask
    task automatic run(input int width, phase, extra, kind);
        int at, bad, wanted, wanted_dl, len;
        bit interrupted;
        clear=1; valid=0; tick(); clear=0;
        link_width=width; span=width*W/8;
        size=0; seen=0; controls=0; faults=0;
        number=12'hffe;
        repeat(phase*width) put(0);
        packet(19+extra);
        // Only 8b/10b permits a cut-through nullification before
        // all declared DWs have arrived. Reuse the cancelled sequence.
        packet(5,1,legacy ? 1+kind%3 : 0);
        if (legacy) while (size%width) put(PAD,1);
        ack();
        packet(3);
        wanted=2; wanted_dl=1; interrupted=0; at=size;
        case (kind)
            0: begin packet(4); wanted=3; bad=-1; end
            1: begin
                packet(3);
                if (legacy) begin bad=at+6; interrupted=1; symbols[bad]={1'b1,END_K}; end
                else begin bad=at+3; symbols[at+2][7]=!symbols[at+2][7]; end
            end
            2: begin
                ack();
                bad=at+(legacy ? 7 : 1);
                symbols[bad]=0;
            end
            3: begin
                if (legacy) begin
                    packet(5);
                    bad=at+2; interrupted=1; symbols[bad]={1'b1,PAD};
                end else begin
                    put_dw(32'h100);
                    // IDL at lane 0 followed by a non-idle byte.
                    bad=at+1;
                end
            end
            5,6: begin
                // Several TLPs can end in one beat. Vary all TLP headers
                // and all DLLPs so slot losses or reordering are visible.
                repeat(6) packet(3);
                for (int i=1;i<=16;i++) ack(i);
                packet(4);
                wanted=9; wanted_dl=17;
                bad=kind==6 ? size : -1;
                if (kind==6) begin
                    if (legacy) put(FTS,1);
                    else put_dw(32'h55);
                end
            end
            4: begin
                bad=at;
                if (legacy) begin put(FTS,1); put(0); put(0); put(0); end
                else put_dw(32'h55);
            end
        endcase
        if (bad>=0) begin
            // Additional syntactically valid frames lie beyond the cut.
            packet(3); ack(); packet(4);
        end
        if (legacy) while (size%width) put(PAD,1);
        if (!legacy && bad<0) begin
            while (size%(16*width)!=16*width-4) put(0);
            put_dw(EDS_TOKEN);
        end else repeat(span) put(0);
        valid=1;
        for (int p=0;p<size;p+=span) begin
            if (p==span || p+span>=size) begin
                valid=0; data='1; data_k='1; tick(); valid=1;
                if (framing_error || |tlp_valid || |dllp_valid) $fatal(1,"event during pause");
            end
            data='1; data_k='1;
            for (int j=0;j<span;j++) {data_k[j],data[8*j+:8]}=p+j<size ? symbols[p+j] : 9'd0;
            block_start=p%(16*width)==0;
            tick();
            if (|bad_tlp || bad_dllp || stream_end!==(!legacy && bad<0 && p+span==size))
                $fatal(1,"W%0d x%0d unexpected integrity event at %0d",W,width,p);
            if (framing_error) begin
                if (bad<p || bad>=p+span || framing_lane!==(16'h1<<(bad%width)) || interrupted_tlp!==interrupted)
                    $fatal(1,"x%0d old%0d kind%0d at%0d expected%0d lanes%h interrupted%b",
                           width,legacy,kind,p,bad,framing_lane,interrupted_tlp);
                faults++;
            end else if (|framing_lane || interrupted_tlp) $fatal(1,"stray framing sideband");
            for (int i=0;i<NT;i++) if (tlp_valid[i]) begin
                len=seen==0 ? 19+extra : seen==(kind>=5 ? 8 : 2) ? 4 : 3;
                if (seen>=wanted || seq[12*i+:12]!==12'(12'hffe+seen) || dwords[11*i+:11]!==len)
                    $fatal(1,"x%0d TLP %0d sequence or length",width,seen);
                for (int k=0;k<len*4;k++)
                    if (tlp[T*i+8*k+:8] !== content(4094+seen,k,len))
                        $fatal(1,"x%0d TLP %0d byte %0d",width,seen,k);
                if ((tlp[T*i+:T]>>(32*len))!=='0) $fatal(1,"x%0d TLP %0d padding",width,seen);
                seen++;
            end
            for (int i=0;i<ND;i++) if (dllp_valid[i]) begin
                if (dllp[32*i+:32]!==ack_packet(0,12'(12'hdb2+controls))) $fatal(1,"DLLP data");
                controls++;
            end
        end
        if (!legacy && bad<0) begin
            valid=0; os_boundary=1; tick(); os_boundary=0;
            if (framing_error || |tlp_valid) $fatal(1,"missing EDS before ordered set");
        end
        if (seen!=wanted || controls!=wanted_dl || faults!=(bad>=0))
            $fatal(1,"x%0d old%0d case%0d TLP%0d DLLP%0d faults%0d",width,legacy,kind,seen,controls,faults);
        scenarios++; packets+=seen;
    endtask

    initial begin
        tick(); rst_n=1;
        for (int old=0;old<2;old++) begin
            legacy=old;
            for (int n=1;n<=N;n*=2)
                for (int p=0;p<W/8;p++)
                    for (int len=0;len<(n>=4 ? n/4 : 1);len++)
                        for (int e=0;e<7;e++) run(n,p,len,e);
        end
        $display("PASS W%0d MAX_PAYLOAD %0d B: %0d streams, %0d TLPs before cut, framing location, interrupt and restart",
                 W,MAX_PAYLOAD,scenarios,packets);
        $finish;
    end
endmodule
