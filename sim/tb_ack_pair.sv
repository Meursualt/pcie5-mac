// Gen1 W32. x1 crosses the 2560, 3840 and 5120 ST deadlines.
// The remote x2 timer is 180 beats ahead. SKPs at beats 140, 460
// and 780 gain two ST each. The reverse write spans 1100 and 1420.
// Removing five ST leaves deskew groups from slot 1 to slot 0.
// IDLE counts whole DWs. On x2 add one Idle ST before the next STP.
// FIRST offers the local short write on x2, the long write on x1.
module tb_ack_pair #(parameter int N=2, IDLE=N==1 ? 0 : 3, FIRST=N==1 ? 1599 : 1594,
                    parameter bit BLOCKED=0);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int M=4096, T=8*(M+20), LEAD=6;
    localparam int LIMIT=M/N+(N==1 ? 47 : 33); // Base 5.0 Table 3-7
    // x1 starts with two beats of channel delay. The first +3 edit
    // gives eleven ST of slack before the three sets remove eight.
    localparam int DELAY=N==1 ? 8 : 0;
    localparam int BIG_ST=N==1 ? 2228+DELAY+3-4*IDLE : 4*1073, BIG_END=BIG_ST+(M+24)/N-1;
    localparam int PAIR=BIG_END+1+(N==1 ? 1 : 0);
    localparam int SMALL_ST=PAIR+3+4/N*IDLE+(N==2 ? 1 : 0), LAST=FIRST+M/(4*N)+48;
    localparam int ADVANCE=N==1 ? 0 : 180, DRAIN=N==1 ? 1600 : 1740;
    localparam int SHIFT=N==1 ? 3 : 1, PRIOR=N==1 ? 2 : 3;
    bit clk, rst_n, active;
    always #8 clk=!clk;
    bit [32*N-1:0] rx_data;
    bit [4*N-1:0] rx_k;
    wire [32*N-1:0] stream, striped, line, stream_data;
    wire [4*N-1:0] keys, stripe_k, line_k, stream_k;
    wire [3:0] block_offset;
    wire [N-1:0] lane_error, os_valid;
    wire [4*N-1:0] os_kind, os_tail;
    wire [3*T-1:0] rx_tlp;
    wire [32:0] rx_dwords;
    wire [2:0] tx_ready, rx_tlp_valid;
    wire tx_take, pause_req, stream_paused, dl_active, outstanding;
    wire overflow, framing_error, bad_tlp, bad_dllp, protocol_error;
    wire fc_error, replay_timeout, malformed_tlp, recovery_req;
    int cycle, accepted, sent, pos, skips, replies, launch, adjacent;
    int received[2], ack_st[2], ended[2], seen, delivered, updated, stream_end, stream_packets;
    bit [3*N-1:0] rx_status;
    bit receiving, tail;
    bit [T+63:0] frame[2], incoming[2];
    bit pop;
    bit [1:0] refreshed;
    always @(negedge clk) pop=sent==2 && ack_st[1]!=0 && (&refreshed) &&
                                  delivered==updated && delivered<2;
    wire [T-1:0] packet=accepted==0 ? T'(frame[0][24+:32*(LEAD-2)]) : T'(frame[1][24+:8*(M+16)]);
    wire running=rst_n && cycle>=0;
    wire [5:0] state=cycle< -4 ? CFG_COMPLETE : cycle<0 ? CFG_IDLE : L0;
    wire stream_valid, rx_error;
    pcie_phy_rx #(.LANES(N)) rx(
        .clk,.rst_n,.state,.gen(3'd1),.disable_scramble(1'b1),.precode(1'b0),
        .check_pattern(1'b0),.seed_index('0),.rx_valid({N{rst_n}}),.rx_data_valid({N{rst_n}}),
        .rx_data,.rx_k,.rx_start_block('0),.rx_header('0),.rx_status,.lane_error,.os_valid,.os_kind,.os_tail,
        .active('1),.link_width(5'(N)),.lane_base('0),.reversed(1'b0),.clear_runs(1'b0),
        .capture_data(rst_n),.framing_error,.stream_valid,.stream_k,.stream_data,.rx_error);
    for (genvar i=0;i<N;i++) begin : check_sets
        int sets, skps;
        always @(posedge clk) if (rst_n) begin
            if (cycle<0 && os_valid[i]) begin
                if (os_kind[4*i+:4]!==OS_TS2 || os_tail[4*i+:4]!==OS_DATA)
                    $fatal(1,"pin %0d preamble set %0d",i,sets);
                sets++;
            end
            if (cycle==0 && sets!=8) $fatal(1,"pin %0d preamble %0d",i,sets);
            if (cycle>0 && os_valid[i]) begin
                if (os_kind[4*i+:4]!==OS_SKP || os_tail[4*i+:4]!==(skps==PRIOR ? OS_SKP : OS_DATA))
                    $fatal(1,"pin %0d SKP %0d at %0d",i,skps,cycle);
                skps+=skps==PRIOR ? 2 : 1;
            end
            if (cycle==LAST && skps!=(LAST+ADVANCE)/320) $fatal(1,"pin %0d saw %0d SKPs",i,skps);
        end
    end
    pcie_dl #(.LANES(N),.MAX_PAYLOAD(M),.RX_DEPTH(2),.RETRY_DEPTH(2),.CPL_DEPTH(2)) dl(
        .clk,.rst_n,.link_up(running),.in_l0(running),.tx_hold(1'b0),.capture_data(running),
        .gen(3'd1),.mps(3'($clog2(M/128))),.link_width(5'(N)),.pclk_rate(5'd0),.symbol_step(running),
        .tx_take,.pause_req,.block_offset,.stream_paused,.tx_data(stream),.tx_k(keys),
        .rx_valid(stream_valid),.block_start(1'b0),.os_boundary(1'b0),.rx_error,
        .rx_data(stream_data),.rx_k(stream_k),
        .link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),.dl_active,
        .tx_valid({2'b0,cycle>=(N==1 && accepted==0 ? 100 : FIRST) && accepted<2}),
        .tx_tlp({{2*T{1'b0}},packet}),
        .tx_dwords(accepted==0 ? 33'(LEAD-2) : 33'(M/4+4)),.tx_ready,.posted_cfg('0),.io_cfg('0),
        .rx_tlp_valid,.rx_tlp,.rx_dwords,.rx_ready(3'(pop)),.pm_valid(1'b0),.block_tlp(1'b0),.ack_only(1'b0),
        .aspm_reject(1'b0),.pm_type('0),.outstanding,.bad_tlp,.bad_dllp,.framing_error,
        .overflow,.protocol_error,.fc_error,.replay_timeout,.malformed_tlp,.recovery_req);
    pcie_lane_map #(.LANES(N)) stripe(.link_width(5'(N)),.lane_base('0),.reversed(1'b0),
        .data_in(stream),.k_in(keys),.data_out(striped),.k_out(stripe_k));
    pcie_phy_tx #(.LANES(N)) tx(
        .clk,.rst_n,.step(running),.state(pcie_pkg::L0),.gen(3'd1),.idle('0),
        .request(pcie_pkg::OS_DATA),.force_exit(1'b0),.reset_interval(1'b0),
        .in_stream(running),.stop_stream(1'b0),.stream_paused,.stream_step(tx_take),
        .block_offset,.pause_req,.link_id('0),.n_fts('0),.rates('0),.control('0),
        .pad_link('0),.pad_lane('0),.lane_id('0),.eq('0),.margin('0),.test_preset('0),
        .pattern_status('0),.jitter('0),.loop_noise('0),.modified(1'b0),.sos(1'b0),
        .seed_index('0),.disable_scramble(1'b1),.precode(1'b0),.stream_data(striped),
        .stream_k(stripe_k),.tx_data(line),.tx_k(line_k));

    function automatic bit [63:0] control(input bit [31:0] p);
        return {END_K,dllp_crc(p),p,SDP};
    endfunction
    function automatic bit [T+63:0] write_frame(input bit reverse, big);
        bit [T+63:0] f;
        bit [31:0] crc;
        int bytes, payload;
        payload=big ? M/4 : 1;
        bytes=4*(payload+(big ? 4 : 3));
        f[23:0]={7'd0,big^reverse,8'd0,STP};
        f[24+:128]=request_header(MWR,big ? 64'h1_00000000 : 64'h1000,
            16'h0000,reverse ? 16'h0100 : 16'h0000,0,0,11'(payload),15,big ? 15 : 0);
        for (int j=0;j<payload;j++)
            f[24+(big ? 128 : 96)+32*j+:32]=32'h12345678+j;
        crc=seq_crc(12'(big^reverse));
        for (int j=0;j<bytes;j++) crc=crc_byte(crc,f[24+8*j+:8]);
        f[24+8*bytes+:40]={END_K,~crc};
        return f;
    endfunction

    // Convert a byte offset in transmission order to a PIPE pin and time slot.
    function automatic int pin(input int b);
        return (b%N)*4+b/N;
    endfunction
    task automatic put(input int b, input bit [7:0] d, input bit k);
        rx_data[8*pin(b)+:8]=d; rx_k[pin(b)]=k;
    endtask

    // Both Retimers add a SKP. The x1 PHY also adds one.
    task automatic fill(input int start);
        for (int j=0;j<4;j++) begin
            int n;
            n=4*cycle+j-start;
            if (n>=0 && n<(N==1 ? 7 : 6)) for (int i=0;i<N;i++) put(N*j+i,n==0 ? COM : SKP,1);
            if (N==1 && n==0) rx_status={N{3'b001}};
        end
    endtask
    task automatic send_dllp(input bit [31:0] p, input int slot);
        bit [63:0] d;
        d=control(p);
        for (int j=0;j<8;j++) begin
            if (j!=0 && (slot*N+j)%(4*N)==0) begin @(negedge clk); cycle++; rx_k=0; rx_data=0; end
            put((slot*N+j)%(4*N),d[8*j+:8],j==0 || j==7);
        end
    endtask

    // Release the large and small writes separately. The returning
    // UpdateFCs account for 256 and 1 additional Posted data credits.
    localparam bit [63:0] ACK0=control(ack_packet(0,0)), ACK1=control(ack_packet(0,1));
    // The local write defers the periodic Posted and NP refresh.
    localparam bit [63:0] REF_P=control(fc_packet(UPDATE,POSTED,2,512,0,0));
    localparam bit [63:0] REF_NP=control(fc_packet(UPDATE,NONPOSTED,2,2,0,0));
    localparam bit [63:0] FC0=control(fc_packet(UPDATE,POSTED,3,768,0,0));
    localparam bit [63:0] FC1_POST=control(fc_packet(UPDATE,POSTED,4,769,0,0));
    logic [31:0] head;
    int sdp_st;
    always @(posedge clk) if (rst_n) begin
        int words, st, p;
        logic [31:0] d;
        logic [3:0] k;
        if (rx_error || |lane_error || overflow || framing_error || bad_tlp || bad_dllp || protocol_error ||
            fc_error || replay_timeout || malformed_tlp || recovery_req)
            $fatal(1,"link error at %0d",cycle);
        if (tx_ready[0]) accepted<=accepted+1;
        active<=dl_active; // Allow the tail of InitFC2-Cpl to finish.
        if (active) begin
            if (pop && rx_tlp_valid[0]) begin
                if (delivered==0) begin
                    if (rx_dwords[10:0]!==1028 || rx_tlp[0+:8*(M+16)]!==incoming[0][24+:8*(M+16)])
                        $fatal(1,"reverse long write");
                end else if (rx_dwords[10:0]!==4 || rx_tlp[127:0]!==incoming[1][24+:128])
                    $fatal(1,"reverse short write");
                delivered++;
            end
            if (N==1 && cycle==BIG_END/4 &&
                {rx_status[2:0],rx_k[3:0],rx_data[31:16]}!=={3'b010,4'hc,COM,END_K})
                $fatal(1,"missing END COM at %0d",cycle);
            if (4*cycle==PAIR) for (int i=0;i<N;i++) begin
                bit start;
                start=i==0 && N==1 && IDLE==0;
                if ({rx_status[3*i+:3],rx_k[4*i+:4],rx_data[32*i+:32]}!==
                        {3'b010,start,3'b111,start ? STP : 8'h00,COM,SKP,COM})
                    $fatal(1,"pin %0d compressed SKP pair at %0d",i,cycle);
            end
            for (int b=0;b<4*N;b++) begin
                p=pin(b);
                if (rx_k[p] && rx_data[8*p+:8]==STP) begin
                    if (receiving || seen>=2 || 4*cycle+b/N!=(seen==0 ? BIG_ST : SMALL_ST))
                        $fatal(1,"unexpected reverse STP");
                    receiving=1;
                end
                if (receiving && rx_k[p] && rx_data[8*p+:8]==END_K) begin
                    received[seen]=4*cycle+b/N; receiving=0; seen++;
                end
            end
            // The large END can still be queued when the small
            // write reaches the pins. Count starts after deskew.
            if (N==2 && stream_valid && stream_end==0)
                for (int j=0;j<4*N;j++) if (stream_k[j]) begin
                    if (stream_data[8*j+:8]==STP) stream_packets++;
                    if (stream_packets==2 && stream_data[8*j+:8]==END_K)
                        stream_end=4*cycle+j/N;
                end
            // Finish a partial packet before repaying elapsed SKP intervals.
            if (pos==0 && !tail && skips<cycle/320) begin
                if ({line_k,line}!=={{4*N{1'b1}},{N{SKP,SKP,SKP,COM}}})
                    $fatal(1,"missing SKP at %0d",cycle);
                skips++;
                if (sent==2 && cycle==ended[1]+1+adjacent) adjacent++;
            end else for (int w=0;w<N;w++) begin
                for (int j=0;j<4;j++) begin
                    p=pin(4*w+j);
                    d[8*j+:8]=line[8*p+:8]; k[j]=line_k[p];
                end
                st=4*cycle+4*w/N;
                if (pos==0 && !tail && skips<cycle/320 && {k,d}!==0)
                    $fatal(1,"new frame before pending SKP at %0d ST",st);
                if (tail) begin
                    if (k!==4'h8) $fatal(1,"DLLP K at %0d ST",st);
                    case ({d,head})
                        ACK0,ACK1: begin
                            int last;
                            last={d,head}==ACK1 ? 1 : 0;
                            if (ack_st[last]!=0 || seen<=last || sdp_st<=received[last])
                                $fatal(1,"unexpected Ack %0d at %0d",last,sdp_st);
                            // Ack1 covers both writes if Ack0 has not appeared.
                            if (ack_st[0]==0) ack_st[0]=sdp_st;
                            if (last==1) ack_st[1]=sdp_st;
                        end
                        REF_P,REF_NP: begin
                            bit np;
                            np={d,head}==REF_NP;
                            if (delivered!=0 || refreshed[np])
                                $fatal(1,"unexpected refresh at %0d",sdp_st);
                            refreshed[np]=1;
                        end
                        FC0,FC1_POST: begin
                            if (delivered<=updated || {d,head}!==(updated==0 ? FC0 : FC1_POST))
                                $fatal(1,"unexpected UpdateFC");
                            updated++;
                        end
                        default: $fatal(1,"DLLP %h at %0d ST",{d,head},sdp_st);
                    endcase
                    tail=0;
                end else if (pos!=0 || (k[0] && d[7:0]==STP)) begin
                    words=sent==0 ? LEAD : M/4+6;
                    if (sent==1 && pos==0) launch=st;
                    if (sent>=2 || d!==frame[sent][32*pos+:32] ||
                        k!==(pos==0 ? 4'h1 : pos==words-1 ? 4'h8 : 4'h0))
                        $fatal(1,"write %0d DW %0d",sent,pos);
                    pos++;
                    if (pos==words) begin ended[sent]=cycle; sent++; pos=0; end
                end else if (k==4'h1 && d[7:0]==SDP) begin
                    head=d; sdp_st=st; tail=1;
                end else if ({k,d}!==0) $fatal(1,"unexpected PIPE DW at %0d ST",st);
            end
        end
    end

    initial begin
        bit [127:0] ts;
        int n;
        frame[0]=write_frame(0,0);
        frame[1]=write_frame(0,1);
        incoming[0]=write_frame(1,1);
        incoming[1]=write_frame(1,0);
        ts={{10{TS2_ID}},8'h08,8'h02,8'd32,8'd0,8'd0,COM};
        repeat(3) @(negedge clk); rst_n=1;
        for (cycle=-42;cycle<=LAST;cycle++) begin
            rx_data=0; rx_k=0; rx_status=0;
            if (cycle< -4) begin
                for (int i=0;i<N;i++) begin
                    ts[23:16]=8'(i);
                    for (int j=0;j<4;j++) begin
                        n=4*(cycle+42)+j;
                        if (n<128) put(j*N+i,ts[8*(n%16)+:8],n%16==0);
                    end
                end
            end else if (cycle>=2 && cycle<14 && !cycle[0]) begin
                n=(cycle-2)/2;
                send_dllp(fc_packet(n<3 ? FC1 : FC2,2'(n%3),n%3==2 ? 0 : 8,
                    n%3==0 ? 512 : n%3==1 ? 8 : 0,0,0),0);
            end else if (N==1 && replies==0 && sent>0 && cycle>=ended[0]+4) begin
                send_dllp(ack_packet(0,0),0);
                replies++;
            end else if (4*cycle+3<BIG_ST) begin
                if (N==1) fill(1280+DELAY);
                else for (int i=0;i<3;i++) fill(4*(320-ADVANCE+320*i)+2*i);
            end else if (4*cycle<=BIG_END) begin
                for (int b=0;b<4*N;b++) begin
                    n=N*(4*cycle-BIG_ST)+b;
                    if (n>=0 && n<M+24) put(b,incoming[0][8*n+:8],n==0 || n==M+23);
                end
                if (N==1 && cycle==BIG_END/4) begin
                    put(3,COM,1);
                    rx_status[2:0]=3'b010;
                end
            end else if (4*cycle<SMALL_ST+24/N) begin
                if (4*cycle==PAIR) begin
                    rx_status={N{3'b010}};
                    for (int b=0;b<3*N;b++) put(b,b/N==1 ? SKP : COM,1);
                end
                for (int b=0;b<4*N;b++) begin
                    n=N*(4*cycle-SMALL_ST)+b;
                    if (n>=0 && n<24) put(b,incoming[1][8*n+:8],n==0 || n==23);
                end
            end else if (cycle==DRAIN) begin
                // Consume the final three ST (x1) or one ST (x2).
                for (int b=N*SHIFT;b<4*N;b++) put(b,b/N==SHIFT ? COM : SKP,1);
                rx_status={N{3'b010}};
            end else if (cycle>DRAIN && (cycle+ADVANCE)%320==0) begin
                rx_data={N{SKP,SKP,SKP,COM}}; rx_k='1;
            end else if (cycle==1880 || cycle==1882) begin
                // Return the initial short write's credit on the Posted refresh.
                send_dllp(cycle==1880 ? fc_packet(UPDATE,POSTED,9,513,0,0) :
                                        fc_packet(UPDATE,NONPOSTED,8,8,0,0),0);
            end else if (replies<sent && cycle>=ended[replies]+4) begin
                send_dllp(ack_packet(0,12'(replies)),cycle<DRAIN ? SHIFT : 0);
                replies++;
            end
            @(negedge clk);
        end
        for (int i=0;i<2;i++)
            $display("Gen1 x%0d FIRST=%0d IDLE=%0d seq=%0d RX END=%0d max STP=%0d Ack SDP=%0d latency=%0d limit=%0d ST",
                N,FIRST,IDLE,i,received[i],launch,ack_st[i],ack_st[i]-received[i],LIMIT);
        if (seen!=2 || received[0]!=BIG_END || received[1]!=SMALL_ST+24/N-1 || ack_st[1]==0)
            $fatal(1,"reverse writes=%0d Ack0=%0d Ack1=%0d",seen,ack_st[0],ack_st[1]);
        if (N==2) begin
            $display("deskew END=%0d ST, beat=%0d slot=%0d",stream_end,stream_end/4,stream_end%4);
            if (stream_end<=received[1] || (stream_end-received[1])%4!=3)
                $fatal(1,"unexpected deskew phase");
        end
        for (int i=0;i<2;i++)
            if (ack_st[i]-received[i]>LIMIT) $fatal(1,"Ack %0d exceeds %0d ST",i,LIMIT);
        if (refreshed!=3) $fatal(1,"missing UpdateFC refresh %b",refreshed);
        if (!BLOCKED && (ack_st[1]>=launch || launch-ack_st[1]>16))
            $fatal(1,"expected Ack before the maximum write");
        if (BLOCKED && (launch<4*FIRST || ack_st[1]<=4*ended[1] ||
                        adjacent!=(N==1 ? 4 : 2)))
            $fatal(1,"expected Ack after max write and SKPs, STP=%0d adjacent=%0d",launch,adjacent);
        if (sent!=2 || outstanding || delivered!=2 || updated!=2 || tail || |rx_tlp_valid || skips!=LAST/320)
            $fatal(1,"writes=%0d delivered=%0d FC=%0d SKPs=%0d",sent,delivered,updated,skips);
        $display("PASS paired SKP");
        $finish;
    end
endmodule
