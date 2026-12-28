// Receive a packed stream of TLPs and DLLPs, including a carry from
// the previous beat and a new header at the end of the current beat.
// The serial reference generates all wire trailers independently.
module tb_spans #(parameter int N=16, W=32);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int B=N*W/8, NT=(B+19)/20, ND=(B+7)/8, T=1184;
    bit clk, rst_n, clear, valid, legacy, block_start;
    bit [4:0] link_width;
    bit [B*8-1:0] data;
    bit [B-1:0] data_k;
    wire [NT-1:0] tv, bad;
    wire [NT*T-1:0] tlp;
    wire [NT*11-1:0] dwords;
    wire [NT*12-1:0] seq;
    wire [ND-1:0] dv;
    wire [ND*32-1:0] dllp;
    wire bad_dllp, framing_error;

    pcie_rx_framer #(.LANES(N),.PIPE_WIDTH(W)) rx(
        .clk,.rst_n,.clear,.legacy,.link_width,.valid,.block_start,.os_boundary(1'b0),
        .data,.data_k,.tlp_valid(tv),.bad_tlp(bad),.tlp,.dwords,.seq,.dllp_valid(dv),
        .dllp,.bad_dllp,.framing_error);
    logic [T-1:0] packet;
    logic [10:0] words;
    logic [11:0] number;
    wire [31:0] tx_crc;
    pcie_lcrc tx(.packet,.dwords(words),.seq(number),.lcrc(tx_crc));

    bit [8:0] stream[0:16383];
    bit [T+23:0] expected[0:95];
    bit [31:0] control[0:95];
    int count, packets, controls, bad_controls, t, f, errors, beats, groups;

    task automatic put(input logic [7:0] symbol,input bit key=0);
        stream[count++]={key,symbol};
    endtask

    task automatic put_tlp(input int payload, input bit cancel, damage);
        logic [31:0] token, crc;
        packet=0;
        words=3+payload;
        packet[95:0]=request_header(payload ? MWR : MRD,64'h2000,0,16'h120,0,number[7:0],
                                    payload ? payload : 1,15,payload>1 ? 15 : 0);
        for (int i=0;i<payload*4;i++) packet[96+8*i+:8]=8'(number+29*i);
        #1;
        if (legacy) begin
            put(STP,1); put({4'b0,number[11:8]}); put(number[7:0]);
        end else begin
            token=stp_token(words+2,number);
            for (int i=0;i<4;i++) put(token[8*i+:8]);
        end
        crc=seq_crc(number);
        for (int i=0;i<words*4;i++) begin
            put(packet[8*i+:8]);
            crc=crc_byte(crc,packet[8*i+:8]);
        end
        if (tx_crc!==~crc) $fatal(1,"transmit trailer seq=%d",number);
        crc=(cancel ? crc : ~crc) ^ damage;
        for (int i=0;i<4;i++) put(crc[8*i+:8]);
        if (legacy) put(cancel ? EDB : END_K,1);
        else if (cancel) repeat(4) put(8'hc0);
        if (!cancel || damage) expected[packets++]={damage,number,words,packet};
        if (!cancel) number++;
    endtask

    task automatic put_dllp(input bit damaged);
        logic [31:0] message;
        logic [15:0] crc;
        message=ack_packet(0,number-1'b1);
        crc=dllp_crc(message)^damaged;
        if (legacy) put(SDP,1);
        else begin put(8'hf0); put(8'hac); end
        for (int i=0;i<4;i++) put(message[8*i+:8]);
        put(crc[7:0]); put(crc[15:8]);
        if (legacy) put(END_K,1);
        if (damaged) bad_controls++;
        else control[controls++]=message;
    endtask

    task automatic cycle;
        #2; clk=1; #2;
        if (framing_error || |(bad & ~tv)) $fatal(1,"unexpected framing error");
        if (bad_dllp) errors++;
        for (int i=0;i<NT;i++) if (tv[i]) begin
            if (t>=packets || {bad[i],seq[12*i+:12],dwords[11*i+:11],tlp[T*i+:T]}!==expected[t])
                $fatal(1,"width %d legacy %b TLP %d seq %d len %d bad %b",
                       link_width,legacy,t,seq[12*i+:12],dwords[11*i+:11],bad[i]);
            t++;
        end
        for (int i=0;i<ND;i++) if (dv[i]) begin
            if (f>=controls || dllp[32*i+:32]!==control[f]) $fatal(1,"DLLP %d",f);
            f++;
        end
        clk=0; #1;
    endtask

    task automatic run(input bit old, input int lanes, phase);
        int span;
        legacy=old; link_width=lanes; span=lanes*W/8;
        count=0; packets=0; controls=0; bad_controls=0;
        t=0; f=0; errors=0; number=12'hff5;
        clear=1; valid=0; cycle(); clear=0;
        repeat(phase*lanes) put(0);
        for (int i=0;i<48;i++) begin
            put_tlp(i<9 ? 0 : (i*7)%33, i%7==2, i%5==1);
            if (i>=9 && i%2==0) put_dllp(i%10==0);
        end
        if (old) while (count%lanes) put(PAD,1);
        repeat(span) put(0);
        for (int pos=0;pos<count;pos+=span) begin
            if (beats%11==7) begin valid=0; data='1; data_k='1; cycle(); end
            valid=1;
            block_start=pos%(16*lanes)==0;
            data='1; data_k='1;
            for (int j=0;j<span;j++)
                {data_k[j],data[8*j+:8]}=pos+j<count ? stream[pos+j] : 9'b0;
            cycle(); beats++;
        end
        if (t!=packets || f!=controls || errors!=bad_controls)
            $fatal(1,"packet totals %d/%d %d/%d %d/%d",t,packets,f,controls,errors,bad_controls);
        groups++;
    endtask
    initial begin
        cycle(); rst_n=1;
        for (int width=1;width<=N;width*=2)
            for (int phase=0;phase<W/8;phase++) begin
                run(0,width,phase);
                run(1,width,phase);
            end
        $display("PASS CRC spans: x%0d W%0d, %0d streams, %0d beats, packed DLLPs, FCS errors and EDB",
                 N,W,groups,beats);
        $finish;
    end
endmodule
