// A complete TS may share its last beat with a second recognized set.
// Check order, fields, and data kept at each byte alignment. Also cover
// pauses and shortened/extended SKPs on the block-aligned path.
module os_event_lane #(parameter int W=32) (output bit done);
    import pcie_pkg::*;
    localparam int B=W/8;
    bit clk, rst_n, idle, step, start_block, symbol_error;
    bit [2:0] gen;
    bit [1:0] header;
    bit [W-1:0] data_in;
    bit [B-1:0] data_k;
    wire [B-1:0] keep;
    wire os_valid, pad_link, pad_lane, inverted, margin_valid;
    wire [3:0] os_kind, os_tail;
    wire [79:0] ts;
    wire [14:0] margin;
    bit [8:0] symbols[0:47];
    bit [3:0] observed[0:7];
    bit swap;
    int size, count, scenarios;
    bit [B-1:0] payload;
    wire [W-1:0] raw;
    // Scrambled payload may match a K symbol. Only marked K bytes
    // on PIPE actually start or extend an ordered set.
    for (genvar i=0;i<B;i++)
        assign raw[i*8+:8]=payload[i] ? COM : data_in[i*8+:8];
    pcie_os_rx #(.PIPE_WIDTH(W)) dut(.shortened('0),.extended(1'b0),.*,.collecting(),.drained(),.past_eios(),.truncated(),.skp_check());

    task automatic clock_event(input bit [B-1:0] wanted);
        #1;
        if (keep!==wanted) $fatal(1,"W%0d keep %b expected %b",W,keep,wanted);
        clk=1; #1;
        if (os_valid) begin
            observed[count++]=os_kind;
            if (os_tail!=OS_DATA) observed[count++]=os_tail;
            if (os_kind==OS_TS1 && (inverted!==swap || pad_link || pad_lane ||
                ts[23:8]!==16'h0053)) $fatal(1,"W%0d TS fields",W);
            if (os_kind==OS_CTL && (!margin_valid || margin!=={8'h9c,7'h38}))
                $fatal(1,"W%0d Control SKP",W);
        end
        clk=0; #1;
    endtask
    task automatic put(input bit [7:0] data,input bit key=0);
        symbols[size++]={key,data};
    endtask
    task automatic reset_lane;
        idle=1; step=0; start_block=0; payload=0; clock_event(0);
        count=0; size=0; idle=0;
    endtask
    task automatic send_symbols(input int lead, input bit pause, input int fault=-1, input bit closes=0);
        bit [B-1:0] mask;
        int last;
        last=size;
        while (size%B) put(0);
        for (int pos=0;pos<size;pos+=B) begin
            step=1;
            for (int i=0;i<B;i++) begin
                {data_k[i],data_in[8*i+:8]}=symbols[pos+i];
                mask[i]=pos+i<lead || (pos+i>=last && !(closes && gen==1));
            end
            payload=mask;
            symbol_error=fault>=pos && fault<pos+B;
            clock_event(mask);
            symbol_error=0;
            if (pause) begin step=0; data_in='1; clock_event(0); end
        end
        idle=1; step=0; clock_event(0);
    endtask
    // A bad beat that straddles two sets invalidates both. The next
    // clean set must survive even when a COM falls inside a word.
    task automatic faulty_ts(input int lead, fault);
        reset_lane();
        repeat(lead) put(0);
        for (int i=0;i<2;i++) begin
            put(COM,1); put(8'h53); put(0); put(32); put(6); put(0);
            repeat(10) put(i==0 ? TS1_ID : TS2_ID);
        end
        send_symbols(lead,1,lead+fault);
        if (count!=int'((lead+fault)/B<(lead+16)/B) || (count!=0 && observed[0]!=OS_TS2))
            $fatal(1,"W%0d offset %0d bad symbol %0d count %0d",W,lead,fault,count);
        scenarios++;
    endtask
    task automatic legacy_sets(input int lead, skips, input bit pause);
        reset_lane();
        repeat(lead) put(0);
        put(COM,1); put(8'h53); put(0); put(32); put(6); put(0);
        repeat(10) put(swap ? ~TS1_ID : TS1_ID);
        if (skips<0) begin
            put(COM,1); put(COM,1); put(0);
            while (size%B) put(0);
            send_symbols(lead,pause);
            if (count!=2 || observed[0]!=OS_TS1 || observed[1]!=OS_BAD)
                $fatal(1,"W%0d missing malformed set following TS1",W);
        end else begin
            if (skips) begin put(COM,1); repeat(skips) put(SKP,1); end
            put(COM,1); repeat(3) put(IDL,1);
            send_symbols(lead,pause,-1,1);
            if (count!=(skips ? 3 : 2) || observed[0]!=OS_TS1 || observed[count-1]!=OS_EIOS ||
                (skips && observed[1]!=OS_SKP))
                $fatal(1,"W%0d lead=%d skips=%d events=%d",W,lead,skips,count);
        end
        scenarios++;
    endtask

    task automatic consecutive_skips(input int lead, runs, input bit pause, sandwich);
        reset_lane();
        repeat(lead) put(0);
        if (sandwich) repeat(runs) begin put(COM,1); put(SKP,1); end
        put(COM,1); repeat(3) put(FTS,1);
        if (sandwich) begin put(COM,1); repeat(2) put(SKP,1); end
        else repeat(runs) begin put(COM,1); put(SKP,1); end
        put(COM,1); repeat(3) put(IDL,1);
        send_symbols(lead,pause,-1,1);
        if (count!=runs+(sandwich ? 3 : 2) || observed[count-1]!=OS_EIOS)
            $fatal(1,"W%0d lead=%d runs=%d events=%d",W,lead,runs,count);
        for (int i=0;i<count-1;i++)
            if (observed[i]!=(i==(sandwich ? runs : 0) ? OS_FTS : OS_SKP))
                $fatal(1,"W%0d event order at %0d",W,i);
        scenarios++;
    endtask

    // The byte value alone is insufficient. At least two of the three
    // IDLs must be K symbols for an 8b/10b electrical idle entry.
    task automatic idle_entry(input int lead, input bit [2:0] key_mask);
        bit match;
        reset_lane();
        repeat(lead) put(0);
        put(COM,1);
        for (int i=0;i<3;i++) put(IDL,key_mask[i]);
        match=$countones(key_mask)>=2;
        if (!match) repeat(12) put(0);
        send_symbols(lead,1,-1,match);
        if (count!=1 || observed[0]!=(match ? OS_EIOS : OS_BAD))
            $fatal(1,"W%0d lead %0d IDL keys %b",W,lead,key_mask);
        scenarios++;
    endtask

    // One lost IDL can itself decode as a K symbol. The next complete
    // EIOS remains visible at Gen2. Gen1 ignores it until relock.
    task automatic damaged_entry(input int lead, bad, input logic [7:0] substitute, input bit skip);
        int hits;
        reset_lane();
        repeat(lead) put(0);
        put(COM,1);
        for (int i=0;i<3;i++) put(i==bad ? substitute : IDL,1);
        if (skip) begin put(COM,1); put(SKP,1); end
        put(COM,1); repeat(3) put(IDL,1);
        send_symbols(lead,1,-1,1);
        hits=0;
        for (int i=0;i<count;i++) begin
            if (observed[i]==OS_EIOS) hits++;
            else if (observed[i]!=OS_SKP) $fatal(1,"W%0d stray event %0d with K%h at %0d",W,observed[i],substitute,bad);
        end
        if (gen==1 ? count!=1 || hits!=1 :
            hits!=2 || observed[count-1]!=OS_EIOS || (skip && observed[count-2]!=OS_SKP))
            $fatal(1,"W%0d EIOS order with K%h at %0d",W,substitute,bad);
        scenarios++;
    endtask

    task automatic long_skips;
        reset_lane(); step=1; data_k='1;
        for (int n=0;n<40;n+=B) begin
            count=0; data_in={B{SKP}};
            if (n==0) data_in[7:0]=COM;
            clock_event(0);
            if (n+B>6 && (count==0 || observed[0]!=OS_BAD))
                $fatal(1,"W%0d overlong SKP lost at %0d",W,n);
        end
        // A data byte matching SKP ends the run and is preserved.
        data_k=0; count=0; clock_event('1);
        if (count) $fatal(1,"W%0d SKP did not end",W);
        scenarios++;
    endtask

    task automatic block_set(input int n, input bit ctl, broken, missing=0);
        reset_lane(); data_k=0;
        repeat(n*4) put(skp_id(gen));
        if (!missing) begin
            put(ctl ? SKP_CTL : SKP_END);
            put(8'h19); put(8'h38); put(8'h9c);
        end
        if (broken) symbols[1]=0;
        header=HDR_OS;
        for (int pos=0;pos<size;pos+=B) begin
            start_block=pos==0; step=1;
            for (int i=0;i<B;i++) data_in[8*i+:8]=symbols[pos+i][7:0];
            clock_event(0);
            step=0; data_in=0; clock_event(0);
        end
        header=HDR_DATA;
        for (int pos=0;pos<16;pos+=B) begin
            start_block=pos==0; step=1; clock_event('1);
        end
        if (count!=1 || observed[0]!=((broken || missing) ? OS_BAD : ctl ? OS_CTL : OS_SKP))
            $fatal(1,"W%0d Gen%0d SKP length %d",W,gen,size);
        scenarios++;
    endtask
    initial begin
        clock_event(0); rst_n=1;
        for (int g=1;g<=2;g++) begin
            gen=g;
            long_skips();
            for (int pos=0;pos<B;pos++)
                for (int n=0;n<16;n++) faulty_ts(pos,n);
            for (int pos=0;pos<B;pos++)
                for (int bad=0;bad<3;bad++) for (int skip=0;skip<2;skip++) begin
                    damaged_entry(pos,bad,COM,skip[0]);
                    damaged_entry(pos,bad,SKP,skip[0]);
                    damaged_entry(pos,bad,FTS,skip[0]);
                    damaged_entry(pos,bad,STP,skip[0]);
                end
            for (int pos=0;pos<B;pos++)
                for (int keys=0;keys<8;keys++) idle_entry(pos,keys);
            for (int pos=0;pos<B;pos++)
                for (int n=-1;n<=5;n++) begin
                    swap=n%2; legacy_sets(pos,n,0);
                    swap=!swap; legacy_sets(pos,n,1);
                    if (n>=0) for (int k=0;k<2;k++) begin
                        consecutive_skips(pos,n,0,k);
                        consecutive_skips(pos,n,1,k);
                    end
                end
        end
        swap=0;
        for (int g=3;g<=5;g++) begin
            gen=g;
            for (int n=1;n<=5;n++) begin
                block_set(n,0,0); block_set(n,0,1); block_set(n,0,0,1);
                if (g>=4) block_set(n,1,0);
            end
        end
        $display("PASS ordered-set boundaries W%0d: %0d streams",W,scenarios);
        done=1;
    end
endmodule

module tb_os_events;
    wire [2:0] done;
    os_event_lane #(.W(8)) bytes8(done[0]);
    os_event_lane #(.W(16)) bytes16(done[1]);
    os_event_lane #(.W(32)) bytes32(done[2]);
    initial begin wait(&done); $finish; end
endmodule
