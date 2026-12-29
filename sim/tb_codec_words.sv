// Compare each accepted PIPE word to a one-bit-at-a-time transmitter.
// The stimulus supplies the masks for each complete ordered set.
module codec_words #(parameter int W=32) (output bit done);
    import pcie_pkg::*;
    localparam int B=W/8;
    bit clk, rst_n, idle, step, disable_scramble, precode, start_block;
    bit [2:0] gen, seed_index;
    bit [1:0] header;
    bit [B-1:0] data_k;
    bit [W-1:0] data_in;
    wire [W-1:0] encoded, decoded;
    wire [22:0] tx_state, rx_state;
    wire tx_par, rx_par;
    bit [22:0] q;
    bit parity, after_data;
    wire clear_parity=idle;
    int balance, beats, singles, doubles, high_hits, low_hits;
    pcie_lane_codec #(.PIPE_WIDTH(W)) tx(.shortened('0),.*, .data_out(encoded),.lfsr(tx_state),
        .skp_check(4'b0),.controls(header==HDR_DATA ? '0 : {data_k,data_in}),
        .parity(tx_par),.parity_error(),.retimer_error());
    pcie_lane_codec #(.PIPE_WIDTH(W),.RX(1)) rx(.shortened('0),.*, .data_in(encoded),.data_out(decoded),
        .skp_check(4'b0),.controls({data_k,encoded}),
        .lfsr(rx_state),.parity(rx_par),.parity_error(),.retimer_error());

    task automatic tick;
        #1; clk=1; #1; clk=0;
    endtask
    task automatic launch(input int lane, input bit coding);
        seed_index=lane; precode=coding; idle=1; step=0;
        q=gen<3 ? 23'hffff : seed(seed_index);
        balance=0; parity=0; after_data=0; tick(); idle=0;
    endtask

    task automatic stream(input bit [127:0] src, input bit [15:0] keys, apply_mask,
                          input bit [1:0] hdr, input bit is_ts=0, input int forced_ones=-1);
        bit prev, v, scrambled;
        bit [W-1:0] expected, check_mask;
        bit [7:0] sym;
        int at, d, limit;
        prev=1;
        if (hdr==HDR_OS && src[7:0]==EIEOS && after_data) balance=0;
        if (hdr==HDR_OS && src[7:0]==SDS) parity=0;
        after_data=hdr==HDR_DATA;
        for (int pos=0;pos<16;pos+=B) begin
            if (beats%5==1) begin
                step=0; data_in='1; tick();
                if (tx_state!==q || rx_state!==q) $fatal(1,"W%0d advanced on gap",W);
            end
            step=1; start_block=gen>=3 && pos==0;
            data_in=src[8*pos+:W]; data_k=keys[pos+:B]; header=hdr; check_mask='1;
            for (int i=0;i<B;i++) begin
                at=pos+i; sym=src[8*at+:8];
                if (is_ts && at>=14 && (limit>31 || limit< -31 ||
                    (at==15 && (limit>15 || limit< -15)))) begin
                    sym=at==14 ? 8'h20 : 8'h08;
                    if (limit<0) sym=~sym;
                    apply_mask[at]=0;
                    check_mask[8*i+:8]=0;
                    if (at==14) doubles++;
                    else if (limit<=31 && limit>=-31) singles++;
                end
                d=0;
                for (int j=0;j<8;j++) begin
                    // Synthetic TS bodies force the encoded bits in either
                    // direction, independently of the lane's current seed.
                    if (forced_ones>=0 && at>0 && at<14) begin
                        sym[j]=(8*(at-1)+j<forced_ones) ^ q[22] ^ (gen==5 && precode && prev);
                        data_in[8*i+j]=sym[j];
                    end
                    scrambled=sym[j] ^ (apply_mask[at] && (gen<3 ? q[15] : q[22]));
                    if (gen>=3 && hdr==HDR_DATA) parity^=scrambled;
                    v=scrambled;
                    if (gen==5 && precode && apply_mask[at]) begin v^=prev; prev=v; end
                    expected[8*i+j]=v;
                    d+=v ? 1 : -1;
                    if (gen>=3) q={q[21:0],1'b0} ^ (q[22] ? 23'h210125 : 0);
                    else if (!(keys[at] && sym==SKP))
                        q={7'b0,q[14:0],1'b0} ^ (q[15] ? 23'h39 : 0);
                end
                if (gen<3 && keys[at] && sym==COM) q=23'hffff;
                if (gen>=3 && hdr==HDR_OS && src[7:0]==EIEOS && at==15) q=seed(seed_index);
                if (is_ts) begin
                    balance+=d;
                    if (balance>511) begin balance=511; high_hits++; end
                    if (balance< -511) begin balance=-511; low_hits++; end
                    if (at==11) limit=balance;
                end
            end
            #1;
            if (encoded!==expected || ((decoded^data_in)&check_mask)!==0)
                $fatal(1,"W%0d G%0d lane%0d beat %d TX %h/%h RX %h/%h",
                       W,gen,seed_index,beats,encoded,expected,decoded,data_in);
            tick(); beats++;
            if (gen>=3 && tx.balance!==11'(balance))
                $fatal(1,"W%0d G%0d beat %0d balance %0d/%0d",W,gen,beats,tx.balance,balance);
            if (tx_state!==q || rx_state!==q || tx_par!==parity || rx_par!==parity)
                $fatal(1,"W%0d G%0d beat %d LFSR %h/%h parity %b/%b",W,gen,beats,tx_state,q,tx_par,parity);
        end
    endtask

    initial begin
        bit [127:0] payload;
        bit [15:0] keys;
        tick(); rst_n=1;
        for (int g=1;g<=2;g++) begin
            gen=g; launch(0,0);
            stream({{10{TS1_ID}},8'h00,8'h3e,8'h20,PAD,PAD,COM},7,0,0);
            stream(128'hffeeddcc_bbaa9988_77665544_33221100,0,'1,0);
            for (int off=0;off<8;off++) for (int n=1;n<=5;n++) begin
                payload=128'hffeeddccbbaa99887766554433221100;
                keys=0; keys[off]=1; payload[8*off+:8]=COM;
                for (int j=1;j<=n;j++) begin
                    keys[off+j]=1; payload[8*(off+j)+:8]=SKP;
                end
                keys[15]=1; payload[127:120]=END_K;
                disable_scramble=off==7 && n==4;
                stream(payload,keys,disable_scramble ? 0 : ~keys,0);
            end
        end
        disable_scramble=0;
        for (int g=3;g<=5;g++) begin
            gen=g;
            for (int lane=0;lane<8;lane++) for (int p=0;p<=(g==5);p++) begin
                launch(lane,p);
                for (int n=0;n<48;n++) begin
                    payload={{10{TS1_ID}},8'h00,8'h3e,8'h20,8'(lane),8'(n),TS1};
                    stream(payload,0,16'hfffe,HDR_OS,1);
                end
                if (lane==0) begin
                    payload={{15{TS2_ID}},TS2};
                    // Reach both sides of the 15 and 31 correction thresholds
                    // at symbol 11, before computing symbols 14 and 15.
                    for (int sign=-1;sign<=1;sign+=2) begin
                        for (int n=14;n<=32;n+=2) if (n<=16 || n>=30) begin
                            launch(lane,p);
                            stream(payload,0,16'hfffe,HDR_OS,1,44+sign*n/2);
                        end
                    end
                    repeat(8) stream(payload,0,16'hfffe,HDR_OS,1,104);
                    repeat(14) stream(payload,0,16'hfffe,HDR_OS,1,0);
                    // EIEOS after a TS preserves running balance.
                    stream(exit_pattern(gen),0,0,HDR_OS);
                end
                stream(sds_pattern(gen),0,0,HDR_OS);
                for (int n=0;n<16;n++) begin
                    for (int b=0;b<16;b++) payload[8*b+:8]=8'(n*19+lane*31+b*11);
                    stream(payload,0,'1,HDR_DATA);
                end
                stream(exit_pattern(gen),0,0,HDR_OS);
            end
        end
        if (!high_hits || !low_hits) $fatal(1,"missing DC saturation");
        if (!singles || !doubles) $fatal(1,"no training balance corrections");
        $display("PASS W%0d: %0d words, all lane seeds, %0d single and %0d paired DC corrections, %0d/%0d saturations",
                 W,beats,singles,doubles,high_hits,low_hits);
        done=1;
    end
endmodule

module tb_codec_words;
    wire [2:0] done;
    codec_words #(.W(8)) byte_lane(done[0]);
    codec_words #(.W(16)) word_lane(done[1]);
    codec_words #(.W(32)) dword_lane(done[2]);
    initial begin wait(&done); $finish; end
endmodule
