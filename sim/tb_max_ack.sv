// Gen1 W32 x1/x2/x4/x8, Base 5.0 Table 3-7. A short write keeps the transmitter
// occupied until a maximum write can start in beat 319. At x4/x8 both
// frames can share the same beat. Count time from pin END to pin SDP.
module tb_max_ack #(parameter int M=4096, N=1, FIRST=N==1 ? 313 : 316,
                    RX_END=314, SLOT=3, EXPECT_SKPS=-1, SHORT=0,
                    parameter bit SHIFT=0, ALIGNED=0);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int T=8*(M+20), RX_FIRST=RX_END-(23+(3-SLOT)*N)/(4*N);
    localparam int LIMIT=M==128 ? (N==1 ? 237 : N==2 ? 128 : N==4 ? 73 : 67) :
                         M==256 ? (N==1 ? 416 : N==2 ? 217 : N==4 ? 118 : 107) :
                         M/N+(N==1 ? 47 : N==2 ? 33 : N==4 ? 26 : 22);
    localparam int LEAD=N<4 ? 6 : 3*N+(ALIGNED ? 0 : N/2); // First frame, in DW including framing
    localparam int LAST=(FIRST>RX_END ? FIRST : RX_END)+M/(4*N)+48;
    bit clk, rst_n, active, pop;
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
    int cycle, accepted, sent, pos, skips, replies, ack_st, launch;
    int received, adjacent;
    wire [3*N-1:0] rx_status=(SHIFT && cycle==-42) || (SHORT!=0 && cycle==288) ? {N{3'b010}} : '0;
    bit receiving, tail, delivered, updated;
    bit [191:0] incoming;
    int ended[2];
    bit [T+63:0] frame[2];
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
    for (genvar i=0;i<N;i++) begin : preamble
        int sets;
        always @(posedge clk) if (rst_n) begin
            if (cycle<0 && os_valid[i]) begin
                if (os_kind[4*i+:4]!==(SHIFT && sets==0 ? OS_SKP : OS_TS2) || os_tail[4*i+:4]!=OS_DATA)
                    $fatal(1,"pin %0d set %0d",i,sets);
                if (SHIFT && sets==0 && cycle!=-41) $fatal(1,"late training SKP on pin %0d",i);
                sets++;
            end
            if (cycle==0 && sets!=8+int'(SHIFT)) $fatal(1,"pin %0d preamble %0d",i,sets);
        end
    end
    pcie_dl #(.LANES(N),.MAX_PAYLOAD(M),.RX_DEPTH(2),.RETRY_DEPTH(2),.CPL_DEPTH(2)) dl(
        .clk,.rst_n,.link_up(running),.in_l0(running),.tx_hold(1'b0),.capture_data(running),
        .gen(3'd1),.mps(3'($clog2(M/128))),.link_width(5'(N)),.pclk_rate(5'd0),.symbol_step(running),
        .tx_take,.pause_req,.block_offset,.stream_paused,.tx_data(stream),.tx_k(keys),
        .rx_valid(stream_valid),.block_start(1'b0),.os_boundary(1'b0),.rx_error,
        .rx_data(stream_data),.rx_k(stream_k),
        .link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),.dl_active,
        .tx_valid({2'b0,cycle>=FIRST && accepted<2}),.tx_tlp({{2*T{1'b0}},packet}),
        .tx_dwords(accepted==0 ? 33'(LEAD-2) : 33'(M/4+4)),.tx_ready,.posted_cfg('0),.io_cfg('0),
        .rx_tlp_valid,.rx_tlp,.rx_dwords,.rx_ready(3'(pop)),.pm_valid(1'b0),.block_tlp(1'b0),.ack_only(1'b0),
        .aspm_reject(1'b0),.pm_type('0),.outstanding,.bad_tlp,.bad_dllp,.framing_error,.overflow,.protocol_error,
        .fc_error,.replay_timeout,.malformed_tlp,.recovery_req);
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
        payload=big ? M/4 : reverse ? 1 : LEAD-5;
        bytes=4*(payload+(big ? 4 : 3));
        f[23:0]={7'd0,big,8'd0,STP};
        f[24+:128]=request_header(MWR,big ? 64'h1_00000000 : 64'h1000,0,
            reverse ? 16'h100 : 0,0,0,11'(payload),15,payload==1 ? 0 : 15);
        for (int j=0;j<payload;j++)
            f[24+(big ? 128 : 96)+32*j+:32]=32'h12345678+j;
        crc=seq_crc(12'(big));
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
    task automatic send_dllp(input bit [31:0] p);
        bit [63:0] d;
        d=control(p);
        for (int j=0;j<8;j++) begin
            if (j==4*N) begin @(negedge clk); cycle++; end
            put(j%(4*N),d[8*j+:8],j==0 || j==7);
        end
    endtask

    // The reverse write remains queued until both writes and Ack have
    // finished, then its single header and data credit must be returned.
    localparam bit [63:0] ACK0=control(ack_packet(0,0));
    localparam bit [63:0] FC=control(fc_packet(UPDATE,POSTED,3,16'(M/8+1),0,0));
    always @(posedge clk) if (rst_n) begin
        int words, st, p;
        logic [31:0] d;
        logic [3:0] k;
        if (rx_error || |lane_error || overflow || framing_error || bad_tlp || bad_dllp ||
            protocol_error || fc_error || replay_timeout || malformed_tlp || recovery_req)
            $fatal(1,"receive error at %0d",cycle);
        if (tx_ready[0]) accepted<=accepted+1;
        active<=dl_active; // Allow the tail of InitFC2-Cpl to finish.
        if (active) begin
            if (pop && rx_tlp_valid[0]) begin
                if (delivered || rx_dwords[10:0]!==4 || rx_tlp[127:0]!==incoming[24+:128])
                    $fatal(1,"reverse write");
                delivered=1;
            end
            for (int b=0;b<4*N;b++) begin
                p=pin(b);
                if (rx_k[p] && rx_data[8*p+:8]==STP) receiving=1;
                if (receiving && rx_k[p] && rx_data[8*p+:8]==END_K) begin
                    received=4*cycle+b/N; receiving=0;
                end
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
                    if ({k,d}!=={4'h8,updated ? FC[63:32] : ACK0[63:32]})
                        $fatal(1,"DLLP tail at %0d ST",st);
                    tail=0;
                end else if (pos!=0 || (k[0] && d[7:0]==STP)) begin
                    words=sent==0 ? LEAD : M/4+6;
                    if (sent==1 && pos==0) launch=st;
                    if (sent>=2 || d!==frame[sent][32*pos+:32] ||
                        k!==(pos==0 ? 4'h1 : pos==words-1 ? 4'h8 : 4'h0))
                        $fatal(1,"write %0d DW %0d",sent,pos);
                    pos++;
                    if (pos==words) begin ended[sent]=cycle; sent++; pos=0; end
                end else if ({k,d}==={4'h1,ACK0[31:0]}) begin
                    if (ack_st!=0 || received==0 || st<=received) $fatal(1,"unexpected Ack");
                    ack_st=st; tail=1;
                end else if ({k,d}==={4'h1,FC[31:0]}) begin
                    if (!delivered || updated) $fatal(1,"unexpected UpdateFC");
                    updated=1; tail=1;
                end else if ({k,d}!==0) $fatal(1,"unexpected PIPE DW at %0d ST",st);
            end
            pop<=sent==2 && ack_st!=0 && !tail;
        end
    end

    initial begin
        bit [127:0] ts;
        int age, n, next_skip;
        frame[0]=write_frame(0,0);
        frame[1]=write_frame(0,1);
        incoming=192'(write_frame(1,0));
        // A 010 report may put a shortened SKP and the next TS2 in one word.
        ts={{10{TS2_ID}},8'h08,8'h02,8'd32,8'd0,8'd0,COM};
        next_skip=SHORT==0 ? 320 : 608;
        repeat(3) @(negedge clk); rst_n=1;
        for (cycle=-42;cycle<=LAST;cycle++) begin
            rx_data=0; rx_k=0;
            if (cycle< -4) begin
                for (int i=0;i<N;i++) begin
                    ts[23:16]=8'(i);
                    for (int j=0;j<4;j++) begin
                        n=4*(cycle+42)+j-(SHIFT ? 2 : 0);
                        if (n<0) put(j*N+i,n==-2 ? COM : SKP,1);
                        else if (n<128) put(j*N+i,ts[8*(n%16)+:8],n%16==0);
                    end
                end
            end else if (cycle>=2 && cycle<14 && !cycle[0]) begin
                n=(cycle-2)/2;
                send_dllp(fc_packet(n<3 ? FC1 : FC2,2'(n%3),n%3==2 ? 0 : 8,
                    n%3==0 ? 512 : n%3==1 ? 8 : 0,0,0));
            end else if (SHORT!=0 && cycle==288) begin
                // After InitFC, remove one to three symbols in the idle stream.
                for (int j=0;j<SHORT;j++)
                    for (int i=0;i<N;i++) put(j*N+i,j==0 ? COM : SKP,1);
            end else if (cycle>=RX_FIRST && cycle<=RX_END) begin
                // SLOT chooses the symbol time of END inside the PIPE beat.
                for (int b=0;b<4*N;b++) begin
                    n=24+4*N*(cycle-RX_END)-(SLOT+1)*N+b;
                    if (n>=0 && n<24) put(b,incoming[8*n+:8],n==0 || n==23);
                end
            end else if (cycle>=next_skip) begin
                rx_data={N{SKP,SKP,SKP,COM}}; rx_k='1; next_skip+=320;
            end else if (replies<sent && cycle>=ended[replies]+4 && cycle!=RX_FIRST-1) begin
                send_dllp(ack_packet(0,12'(replies)));
                replies++;
            end
            @(negedge clk);
        end
        if (sent!=2 || outstanding || !updated || tail || received!=4*RX_END+SLOT ||
            ack_st==0 || skips!=LAST/320)
            $fatal(1,"writes=%0d Ack=%0d FC=%b SKPs=%0d adjacent=%0d",sent,ack_st,updated,skips,adjacent);
        if (EXPECT_SKPS>=0 && (launch!=4*FIRST+4*LEAD/N || adjacent!=EXPECT_SKPS))
            $fatal(1,"max STP at %0d ST with %0d adjacent SKPs",launch,adjacent);
        age=ack_st-received;
        if (age>LIMIT)
            $fatal(1,"x%0d RX END %0d max STP %0d Ack %0d, %0d ST > %0d",N,received,launch,ack_st,age,LIMIT);
        $display("PASS Gen1 x%0d MPS=%0d max STP %0d Ack %0d after %0d ST, %0d adjacent SKPs",
                 N,M,launch,ack_st,age,adjacent);
        $finish;
    end
endmodule
