// Logical lane diagnostics and packet boundaries at variable Link widths.
// position is the linear byte index in the link's striped Data Stream.
module tb_token_edges;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    bit clk, rst_n, clear, valid, legacy, block_start, os_boundary;
    bit [4:0] link_width;
    logic [511:0] data;
    bit [63:0] data_k;
    wire [3:0] tv, bad;
    wire [7:0] dv;
    wire [47:0] seq;
    wire [15:0] framing_lane;
    wire framing_error, bad_dllp, stream_end;
    logic [8:0] bytes[0:383];
    int span, last, good, failures, streams;

    pcie_rx_framer #(.LANES(16)) dut(
        .clk,.rst_n,.clear,.legacy,.link_width,.valid,.block_start,.os_boundary,
        .data,.data_k,.tlp_valid(tv),.bad_tlp(bad),.seq,.dllp_valid(dv),
        .bad_dllp,.framing_error,.stream_end,.framing_lane);

    task automatic clock_beat;
        #1; clk=1; #1; clk=0; #1;
    endtask

    task automatic prepare(input bit old);
        clear=1; legacy=old; valid=0; os_boundary=0; block_start=0;
        clock_beat(); clear=0;
        for (int i=0;i<384;i++) bytes[i]=0;
        last=0;
    endtask

    task automatic emit(input logic [7:0] value, input bit key=0);
        bytes[last++]={key,value};
    endtask

    task automatic frame(input bit cancel, input int content);
        logic [31:0] token, crc;
        logic [7:0] b;
        if (legacy) begin
            emit(STP,1); emit(8'ha); emit(8'h52);
        end else begin
            token=stp_token(11'(content/4+2),12'ha52);
            for (int i=0;i<4;i++) emit(token[8*i+:8]);
        end
        crc=seq_crc(12'ha52);
        for (int i=0;i<content;i++) begin
            b=8'(37*i+1); emit(b); crc=crc_byte(crc,b);
        end
        if (!cancel) crc=~crc;
        for (int i=0;i<4;i++) emit(crc[8*i+:8]);
        if (legacy) emit(cancel ? EDB : END_K,1);
        else if (cancel) repeat(4) emit(8'hc0);
    endtask

    task automatic consume(input int wrong, wanted, input bit expect_eds=0, input logic [15:0] mask=1);
        int count, events;
        valid=1; count=0; events=0;
        for (int pos=0;pos<last;pos+=span) begin
            data=0; data_k=0; block_start=pos%(16*link_width)==0;
            for (int i=0;i<span;i++) {data_k[i],data[8*i+:8]}=bytes[pos+i];
            clock_beat();
            if (framing_error) begin
                events++;
                if (wrong<0 || framing_lane!==(mask<<(wrong%link_width)))
                    $fatal(1,"width=%d position=%d lanes=%h",link_width,wrong,framing_lane);
            end
            if (|bad || |dv || bad_dllp) $fatal(1,"unexpected integrity event");
            for (int i=0;i<4;i++) if (tv[i]) begin
                if (seq[12*i+:12]!==12'ha52) $fatal(1,"sequence changed");
                count++;
            end
        end
        if (count!=wanted || events!=(wrong>=0) || stream_end!=expect_eds)
            $fatal(1,"width=%d old=%b wrong=%d got %d TLPs and %d errors",link_width,legacy,wrong,count,events);
        if (events) begin
            // Discard through the remainder of this stream.
            data='1; data_k='1; clock_beat();
            if (framing_error || |tv || |dv) $fatal(1,"continued after framing error");
        end
        good+=count; failures+=events; streams++;
    endtask

    task automatic check_eds(input int width);
        int limit, content;
        logic [31:0] token;
        // Section 4.2.2.3.3. The EDS starts just after a complete TLP.
        // Align the TLP to lane 0, including on x16.
        limit=width==1 ? 32 : 16*width;
        content=width==16 ? 20 : 12;
        for (int b=-1;b<32;b++) begin
            prepare(0); last=limit-content-12;
            frame(0,content);
            token=b<0 ? EDS_TOKEN : EDS_TOKEN ^ (32'd1<<b);
            for (int i=0;i<4;i++) emit(token[8*i+:8]);
            // A bad identifier is detected immediately. Other fields
            // are checked when the last byte of the token arrives.
            consume(b<0 ? -1 : b<4 ? limit-4 : limit-1,1,b<0);
            if (b<0) begin
                os_boundary=1; valid=0; clock_beat();
                if (framing_error) $fatal(1,"valid ordered-set boundary");
            end
        end
        // The same four bytes anywhere else cannot end this block.
        for (int pos=0;pos<16*width;pos+=width<4 ? width : 4) begin
            if (pos!=16*width-4) begin
                prepare(0); last=pos;
                for (int i=0;i<4;i++) emit(EDS_TOKEN[8*i+:8]);
                consume(pos+3,0);
            end
        end
    endtask

    initial begin
        clock_beat(); rst_n=1;
        for (int width=1;width<=16;width*=2) begin
            link_width=width; span=4*width;
            // Header starts on the last possible symbol or DW. The next
            // header simultaneously decides the end of the preceding TLP.
            prepare(0);
            last=span-(width<4 ? width : 4);
            frame(0,12); frame(0,12); frame(1,12); frame(0,12); emit(0);
            consume(-1,3);
            prepare(0); last=span-width;
            emit(8'hf0); emit(8'had);
            consume(last-1,0);
            prepare(0); last=span-width;
            frame(1,12); bytes[last-2]=0;
            consume(last-2,0);
            check_eds(width);
            if (width>1) begin
                prepare(0); last=span-width;
                emit(0); emit(8'h77); consume(last-1,0);
            end
            // Check the location of an unexpected K in the header,
            // payload of a DLLP and the tail of a cut-through EDB.
            for (int k=1;k<=6;k++) begin
                prepare(1); emit(SDP,1);
                repeat(6) emit(0);
                emit(END_K,1); bytes[k]={1'b1,8'h31};
                consume(k,0);
            end
            // An unknown nibble must not hide a definite violation.
            for (int z=0;z<2;z++) begin
                if (width<4) begin
                    prepare(0); last=span-width;
                    emit(8'hf0); emit(z ? 8'hbz : 8'hbx);
                    consume(last-1,0);
                    prepare(0); last=span-width;
                    frame(1,12);
                    bytes[last-3]=z ? 8'hcz : 8'hcx;
                    bytes[last-2]=0;
                    consume(last-2,0);
                end else for (int lane=0;lane<width;lane+=4) begin
                    prepare(0); last=span-width+lane;
                    emit(z ? 8'h0z : 8'h0x); emit(1);
                    consume(last-1,0);
                end
            end
            if (width>=4) begin
                // All erroneous bytes following one IDL or EDB start
                // belong to the same framing violation.
                for (int lane=0;lane<width;lane+=4) for (int m=1;m<8;m++) begin
                    prepare(0); last=span-width+lane;
                    emit(0);
                    for (int k=0;k<3;k++) emit(m[k] ? 8'h31 : 0);
                    consume(last-4,0,0,16'(m<<1));
                    prepare(0); last=span-width+lane;
                    frame(1,12);
                    for (int k=0;k<3;k++) if (m[k]) bytes[last-3+k]=8'h31;
                    consume(last-4,0,0,16'(m<<1));
                end
                for (int k=1;k<=3;k++) begin
                    prepare(1); frame(1,12+k);
                    while (last%width) emit(PAD,1);
                    frame(0,12);
                    while (last%width) emit(PAD,1);
                    consume(-1,1);
                    prepare(1); frame(1,12+k); emit(SKP,1);
                    consume(last-1,0);
                end
            end
        end
        if (1'bx !== 1'b0) begin
            // A single uncertain IDL bit in the preceding DW must not
            // hide a valid STP on Lane 0 of the next symbol time.
            for (int n=4;n<=16;n*=2) for (int z=0;z<2;z++) for (int b=0;b<8;b++) begin
                link_width=n; span=4*n;
                prepare(0); last=2*n;
                bytes[last-4][b]=z ? 1'bz : 1'bx;
                frame(0,12); emit(0); consume(-1,1);
                if (bad!==0) $fatal(1,"uncertain byte affected next packet");
            end
            // An unknown in the rest of that DW can affect frame validity.
            link_width=4; span=16;
            for (int z=0;z<2;z++) begin
                prepare(0); last=4;
                bytes[1]=z ? 9'h0zz : 9'h0xx;
                frame(0,12); consume(-1,1);
                if (bad[0]===1'b0) $fatal(1,"uncertain IDL gave clean LCRC");
            end
            prepare(0); frame(0,12); consume(-1,1);
            if (bad[0]!==1'b0) $fatal(1,"LCRC did not recover after clear");
        end
        $display("PASS token edges: %0d streams, %0d accepted TLPs, %0d located framing errors",
                 streams,good,failures);
        $finish;
    end
endmodule
