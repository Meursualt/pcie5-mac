// Gen1/2 W32. The 010 report belongs to COM SKP. The next COM
// starts Recovery. On logical lane BAD_LANE, DAMAGE=1 clears its K bit and
// DAMAGE=2 replaces Link Number with K.SDP. FIRST=1 leads with the
// other lanes, including logical lane 8 on x16.
module tb_skp_recovery #(parameter int G=2, DAMAGE=1, parameter bit FIRST=1,
                         parameter int LANES=2, parameter bit REVERSE=0, parameter int BAD_LANE=0);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    localparam int HALF_BEAT=G==1 ? 2 : 1, REF=REVERSE ? LANES-1 : 0;
    localparam int PIN=REVERSE ? LANES-1-BAD_LANE : BAD_LANE;
    bit clk, rst_n, saw_ts1;
    always #2 clk=!clk;
    bit [5:0] state;
    bit [3*LANES-1:0] rx_status;
    bit [LANES-1:0] rx_data_valid;
    bit [32*LANES-1:0] rx_data;
    bit [4*LANES-1:0] rx_k;
    wire [LANES-1:0] os_valid, lane_error;
    wire [4*LANES-1:0] os_kind, os_tail, run, stream_k;
    wire [80*LANES-1:0] last_ts;
    wire [32*LANES-1:0] stream_data;
    wire stream_valid, rx_error;
    pcie_phy_rx #(.LANES(LANES),.PIPE_WIDTH(32)) rx(
        .clk,.rst_n,.state,.gen(3'(G)),.disable_scramble(1'b0),.precode(1'b0),
        .check_pattern(1'b0),.seed_index({LANES{3'b0}}),.rx_valid({LANES{rst_n}}),.rx_data_valid,
        .rx_data,.rx_k,.rx_status,.rx_start_block({LANES{1'b0}}),.rx_header({LANES{2'b0}}),
        .active({LANES{1'b1}}),.link_width(5'(LANES)),.lane_base(4'b0),.reversed(REVERSE),.clear_runs(1'b0),
        .capture_data(rst_n),.framing_error(1'b0),.os_valid,.os_kind,.os_tail,.lane_error,
        .last_ts,.run,.stream_valid,.stream_k,.stream_data,.rx_error);

    int beats, count[LANES], skipped[LANES], faults;
    always @(posedge clk) if (rst_n) begin
        if (rx_error || |lane_error) begin
            if (DAMAGE!=2 || faults!=0 || !rx_error || lane_error!==(LANES'(1)<<PIN) ||
                !os_valid[PIN] || os_kind[4*PIN+:4]!==OS_BAD || count[PIN]!=0)
                $fatal(1,"receiver fault %b",lane_error);
            faults<=faults+1;
        end
        if (stream_valid) begin
            if (beats>=4 || {stream_k,stream_data}!==0)
                $fatal(1,"unexpected stream beat %0d K=%h data=%h",beats,stream_k,stream_data);
            beats<=beats+1;
        end
        for (int i=0;i<LANES;i++) if (os_valid[i]) begin
            skipped[i]<=skipped[i]+int'(os_kind[4*i+:4]==OS_SKP)+int'(os_tail[4*i+:4]==OS_SKP);
            if (os_kind[4*i+:4]==OS_TS1) begin
                count[i]<=count[i]+1;
                saw_ts1<=1;
            end
        end
    end

    initial begin
        bit [127:0] ts1[LANES], ts2[LANES], idles, word;
        bit [15:0] q;
        bit [8:0] sym;
        int n, p;
        for (int i=0;i<LANES;i++) begin
            ts1[i]={{10{TS1_ID}},8'b0,8'h06,8'd32,8'(REVERSE ? LANES-1-i : i),8'h15,COM};
            ts2[i]={{10{TS2_ID}},ts1[i][47:0]};
        end
        // The fifteen unmasked TS2 data symbols still advance the LFSR.
        q='1;
        for (int b=0;b<31*8;b++) begin
            if (b>=15*8) idles[b-15*8]=q[15];
            q={q[14:0],1'b0} ^ (q[15] ? 16'h0039 : 16'b0);
        end
        repeat(3) @(negedge clk);
        rst_n=1;
        // One TS2, sixteen Idles, one shortened SKP, four TS1s and
        // the first two symbols of the next TS1 to fill the last word.
        for (int t=0;t<100;t+=4) begin
            state=t<16 ? RC_CONFIG : t<24 ? RC_IDLE : saw_ts1 ? RC_LOCK : L0;
            for (int phase=0;phase<2;phase++) begin
                for (int i=0;i<LANES;i++) if ((i!=REF)==(phase[0]^FIRST)) begin
                    word=t<16 ? ts2[i] : t<32 ? idles : ts1[i];
                    for (int j=0;j<4;j++) begin
                        n=t+j;
                        p=n<32 ? n%16 : (n-34)%16;
                        if (n==32 || n==33) sym={1'b1,n==32 ? COM : SKP};
                        else if (DAMAGE==1 && i==PIN && n==34) sym={1'b0,COM};
                        else if (DAMAGE==2 && i==PIN && n==35) sym={1'b1,SDP};
                        else sym={n==0 || (n>=34 && p==0),word[8*p+:8]};
                        {rx_k[4*i+j],rx_data[32*i+8*j+:8]}=sym;
                    end
                    rx_data_valid[i]=1;
                    if (t==32) rx_status[3*i+:3]=3'b010;
                end
                @(negedge clk);
                rx_data_valid=0; rx_status=0;
                repeat(HALF_BEAT-1) @(negedge clk);
            end
        end
        // Drain up to sixteen buffered words, the result, parser and watcher.
        repeat(19) @(negedge clk);
        if (beats!=4 || faults!=int'(DAMAGE==2)) $fatal(1,"Idle beats %0d faults %0d",beats,faults);
        for (int i=0;i<LANES;i++) begin
            int expected;
            expected=i==PIN && DAMAGE!=0 ? 3 : 4;
            if (skipped[i]!=1 || count[i]!=expected || run[4*i+:4]!==4'(expected) ||
                last_ts[80*i+:80]!==ts1[i][79:0])
                $fatal(1,"pin %0d SKP %0d TS1 count %0d run %h last %h",i,skipped[i],
                       count[i],run[4*i+:4],last_ts[80*i+:80]);
        end
        $display("PASS Gen%0d x%0d W32 Recovery DAMAGE=%0d FIRST=%b REVERSE=%b PIN=%0d",G,LANES,DAMAGE,FIRST,REVERSE,PIN);
        $finish;
    end
endmodule
