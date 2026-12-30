// Gen1 x1. FIRST offers the local write. Move the reverse 4 KiB
// write earlier by IDLE DW so its successor's END stays in the same slot.
// W8: the short END is at 6396 ST. FIRST=6398 offers a long write
// two ST later, just before the 6400 ST deadline. FIRST=6399 lets a
// queued Ack compete with that write. W16 and W32 exercise packed SKPs.
// BLOCKED expects the write and four SKPs before Ack1, otherwise Ack1 leads.
module tb_ack_narrow #(parameter int W=8, IDLE=2, FIRST=6398/(W/8),
                       parameter bit BLOCKED=W==8 && FIRST<6399);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int B=W/8, M=4096, T=8*(M+20), LIMIT=4143;
    localparam int PAIR=(W==8 ? 6371 : W==16 ? 6364 : 6360)-4*IDLE;
    localparam int SPAN=W==32 ? 3 : 2, SHIFT=W==32 ? 3 : 1;
    localparam int BIG=PAIR-1-(M+24), SMALL=PAIR+SPAN+4*IDLE;
    localparam int LAST=FIRST*B+M+256;
    bit clk, rst_n, pop, accepted;
    always #(2*B) clk=!clk;
    int st, launch, tx_end, received[2], ack[2], delivered, updated, sets, skips;
    bit [1:0] refresh;
    bit [T+63:0] local_write, incoming[2];
    bit [W-1:0] rx_data;
    bit [B-1:0] rx_k;
    bit [2:0] rx_status;
    wire [W-1:0] stream, line, stream_data;
    wire [B-1:0] keys, line_k, stream_k;
    wire [3:0] block_offset, os_kind, os_tail;
    wire [3*T-1:0] rx_tlp;
    wire [32:0] rx_dwords;
    wire [2:0] tx_ready, rx_tlp_valid;
    wire tx_take, pause_req, stream_paused, outstanding;
    wire lane_error, os_valid, stream_valid, rx_error;
    wire overflow, framing_error, bad_tlp, bad_dllp, protocol_error;
    wire fc_error, replay_timeout, malformed_tlp, recovery_req;
    wire running=rst_n && st>=0;
    wire [5:0] state=st< -16 ? CFG_COMPLETE : st<0 ? CFG_IDLE : L0;
    wire [T-1:0] packet=T'(local_write[24+:8*(M+16)]);
    pcie_phy_rx #(.LANES(1),.PIPE_WIDTH(W)) rx(
        .clk,.rst_n,.state,.gen(3'd1),.disable_scramble(1'b1),.precode(1'b0),
        .check_pattern(1'b0),.seed_index('0),.rx_valid(rst_n),.rx_data_valid(rst_n),
        .rx_data,.rx_k,.rx_start_block('0),.rx_header('0),.rx_status,.lane_error,.os_valid,.os_kind,.os_tail,
        .active('1),.link_width(5'd1),.lane_base('0),.reversed(1'b0),.clear_runs(1'b0),
        .capture_data(rst_n),.framing_error,.stream_valid,.stream_k,.stream_data,.rx_error);
    pcie_dl #(.LANES(1),.PIPE_WIDTH(W),.MAX_PAYLOAD(M),.RX_DEPTH(2),.RETRY_DEPTH(2),.CPL_DEPTH(2)) dl(
        .clk,.rst_n,.link_up(running),.in_l0(running),.tx_hold(1'b0),.capture_data(running),
        .gen(3'd1),.mps(3'($clog2(M/128))),.link_width(5'd1),.pclk_rate(5'($clog2(4/B))),.symbol_step(running),
        .tx_take,.pause_req,.block_offset,.stream_paused,.tx_data(stream),.tx_k(keys),
        .rx_valid(stream_valid),.block_start(1'b0),.os_boundary(1'b0),.rx_error,
        .rx_data(stream_data),.rx_k(stream_k),
        .link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),
        .tx_valid({2'b0,st>=FIRST*B && !accepted}),
        .tx_tlp({{2*T{1'b0}},packet}),
        .tx_dwords(33'd1028),.tx_ready,.posted_cfg('0),.io_cfg('0),
        .rx_tlp_valid,.rx_tlp,.rx_dwords,.rx_ready(3'(pop)),.pm_valid(1'b0),.block_tlp(1'b0),.ack_only(1'b0),
        .aspm_reject(1'b0),.pm_type('0),.outstanding,.bad_tlp,.bad_dllp,.framing_error,
        .overflow,.protocol_error,.fc_error,.replay_timeout,.malformed_tlp,.recovery_req);
    pcie_phy_tx #(.LANES(1),.PIPE_WIDTH(W)) tx(
        .clk,.rst_n,.step(running),.state(pcie_pkg::L0),.gen(3'd1),.idle('0),
        .request(pcie_pkg::OS_DATA),.force_exit(1'b0),.reset_interval(1'b0),
        .in_stream(running),.stop_stream(1'b0),.stream_paused,.stream_step(tx_take),
        .block_offset,.pause_req,.link_id('0),.n_fts('0),.rates('0),.control('0),
        .pad_link('0),.pad_lane('0),.lane_id('0),.eq('0),.margin('0),.test_preset('0),
        .pattern_status('0),.jitter('0),.loop_noise('0),.modified(1'b0),.sos(1'b0),
        .seed_index('0),.disable_scramble(1'b1),.precode(1'b0),.stream_data(stream),
        .stream_k(keys),.tx_data(line),.tx_k(line_k));

    function automatic bit [63:0] control(input bit [31:0] p);
        return {END_K,dllp_crc(p),p,SDP};
    endfunction
    function automatic bit [T+63:0] write_frame(input bit reverse, big);
        bit [T+63:0] f;
        bit [31:0] crc;
        int bytes, payload;
        payload=big ? M/4 : 1;
        bytes=4*(payload+(big ? 4 : 3));
        f[23:0]={7'd0,!big,8'd0,STP};
        f[24+:128]=request_header(MWR,big ? 64'h1_00000000 : 64'h1000,
            16'h0000,reverse ? 16'h0100 : 16'h0000,0,0,11'(payload),15,big ? 15 : 0);
        for (int j=0;j<payload;j++)
            f[24+(big ? 128 : 96)+32*j+:32]=32'h12345678+j;
        crc=seq_crc(12'(!big));
        for (int j=0;j<bytes;j++) crc=crc_byte(crc,f[24+8*j+:8]);
        f[24+8*bytes+:40]={END_K,~crc};
        return f;
    endfunction

    localparam bit [63:0] ACK0=control(ack_packet(0,0)), ACK1=control(ack_packet(0,1));
    // The local write defers the periodic Posted and NP refresh.
    localparam bit [63:0] REF_P=control(fc_packet(UPDATE,POSTED,2,512,0,0));
    localparam bit [63:0] REF_NP=control(fc_packet(UPDATE,NONPOSTED,2,2,0,0));
    localparam bit [63:0] FC0=control(fc_packet(UPDATE,POSTED,3,768,0,0));
    localparam bit [63:0] FC1_POST=control(fc_packet(UPDATE,POSTED,4,769,0,0));
    int dpos, pos, skp_pos, sdp_st, seen, adjacent;
    bit receiving;
    logic [63:0] dllp;
    always @(negedge clk) pop=tx_end!=0 && ack[1]!=0 && (&refresh) &&
                                  delivered==updated && delivered<2;

    always @(posedge clk) if (rst_n) begin
        logic [8:0] sym;
        if (rx_error || lane_error || overflow || framing_error || bad_tlp || bad_dllp ||
            protocol_error || fc_error || replay_timeout || malformed_tlp || recovery_req)
            $fatal(1,"link error at %0d ST",st);
        if (tx_ready[0]) accepted<=1;
        if (os_valid) begin
            bit paired;
            paired=W>8 && sets==10;
            if ({os_kind,os_tail}!==(sets<8 ? {OS_TS2,OS_DATA} :
                paired ? {OS_SKP,OS_SKP} : {OS_SKP,OS_DATA}))
                $fatal(1,"set %0d at %0d ST",sets,st);
            sets+=paired ? 2 : 1;
        end
        if (pop && rx_tlp_valid[0]) begin
            if (delivered==0) begin
                if (rx_dwords[10:0]!==1028 || rx_tlp[0+:8*(M+16)]!==incoming[0][24+:8*(M+16)])
                    $fatal(1,"reverse long write");
            end else if (rx_dwords[10:0]!==4 || rx_tlp[127:0]!==incoming[1][24+:128])
                $fatal(1,"reverse short write");
            delivered++;
        end
        // InitFC2 is complete before the first SKP. Inspect each pin
        // symbol in order, even when the SKP or DLLP spans several beats.
        if (st>=128) for (int j=0;j<B;j++) begin
            if (rx_k[j] && rx_data[8*j+:8]==STP) receiving=1;
            if (receiving && rx_k[j] && rx_data[8*j+:8]==END_K) begin
                received[seen]=st+j; seen++; receiving=0;
            end
            sym={line_k[j],line[8*j+:8]};
            if (pos==0 && dpos==0 && skips<st/1280) begin
                if (sym!=={1'b1,skp_pos==0 ? COM : SKP}) $fatal(1,"missing SKP at %0d",st+j);
                skp_pos++;
                if (skp_pos==4) begin
                    if (tx_end!=0 && st+j==tx_end+4*(adjacent+1)) adjacent++;
                    skips++; skp_pos=0;
                end
            end else if (pos!=0 || sym=={1'b1,STP}) begin
                if (pos==0) launch=st+j;
                if (tx_end!=0 || sym!=={pos==0 || pos==M+23,local_write[8*pos+:8]})
                    $fatal(1,"write byte %0d at %0d",pos,st+j);
                pos++;
                if (pos==M+24) begin tx_end=st+j; pos=0; end
            end else if (dpos!=0 || sym=={1'b1,SDP}) begin
                if (dpos==0) sdp_st=st+j;
                if (sym[8]!==(dpos==0 || dpos==7)) $fatal(1,"DLLP K at %0d",st+j);
                dllp[8*dpos+:8]=sym[7:0];
                dpos++;
                if (dpos==8) begin
                    case (dllp)
                        ACK0,ACK1: begin
                            int last;
                            last=dllp==ACK1 ? 1 : 0;
                            if (ack[last]!=0 || seen<=last || sdp_st<=received[last])
                                $fatal(1,"unexpected Ack %0d at %0d",last,sdp_st);
                            if (ack[0]==0) ack[0]=sdp_st;
                            if (last==1) ack[1]=sdp_st;
                        end
                        REF_P,REF_NP: begin
                            if (delivered!=0 || refresh[dllp==REF_NP]) $fatal(1,"unexpected refresh");
                            refresh[dllp==REF_NP]=1;
                        end
                        FC0,FC1_POST: begin
                            if (delivered<=updated || dllp!==(updated==0 ? FC0 : FC1_POST))
                                $fatal(1,"unexpected UpdateFC");
                            updated++;
                        end
                        default: $fatal(1,"DLLP %h at %0d ST",dllp,sdp_st);
                    endcase
                    dpos=0;
                end
            end else if (sym!==0) $fatal(1,"symbol %h at %0d ST",sym,st+j);
        end
    end

    initial begin
        bit [127:0] ts;
        bit [63:0] d;
        bit [8:0] sym;
        int n, t, index;
        local_write=write_frame(0,1);
        incoming[0]=write_frame(1,1);
        incoming[1]=write_frame(1,0);
        ts={{10{TS2_ID}},8'h08,8'h02,8'd32,8'd0,8'd0,COM};
        repeat(3) @(negedge clk);
        rst_n=1;
        for (st=-144;st<=LAST;st+=B) begin
            rx_status=0;
            for (int j=0;j<B;j++) begin
                t=st+j;
                sym=0;
                if (t< -16) sym={t%16==0,ts[8*((t+144)%16)+:8]};
                else if (t>=8 && t<56) begin
                    index=(t-8)/8;
                    d=control(fc_packet(index<3 ? FC1 : FC2,2'(index%3),index%3==2 ? 0 : 8,
                              index%3==0 ? 512 : index%3==1 ? 8 : 0,0,0));
                    sym={t%8==0 || t%8==7,d[8*(t%8)+:8]};
                end else if (t>=1288 && t<1288+(W==32 ? 7 : 6)) begin
                    // Eight ST of delay plus two Retimer insertions.
                    sym={1'b1,t==1288 ? COM : SKP};
                    if (t==1288 && W==32) rx_status=3'b001;
                end else if (t>=BIG && t<PAIR-1) begin
                    n=t-BIG;
                    sym={n==0 || n==M+23,incoming[0][8*n+:8]};
                end else if (t>=PAIR-1 && t<PAIR+SPAN) begin
                    // Three sets due at 2560, 3840 and 5120 ST.
                    // W8 reports each lone COM separately.
                    sym={1'b1,W==32 && t==PAIR+1 ? SKP : COM};
                    rx_status=3'b010;
                end else if (t>=SMALL && t<SMALL+24) begin
                    n=t-SMALL;
                    sym={n==0 || n==23,incoming[1][8*n+:8]};
                end else if (t>=6400+SHIFT && t<6404) begin
                    sym={1'b1,t==6400+SHIFT ? COM : SKP};
                    if (t==6400+SHIFT) rx_status=3'b010;
                end else if (t>=7680 && t%1280<4) sym={1'b1,t%1280==0 ? COM : SKP};
                else if (t>=7520 && t<7536) begin
                    d=control(t<7528 ? fc_packet(UPDATE,POSTED,8,512,0,0) :
                                      fc_packet(UPDATE,NONPOSTED,8,8,0,0));
                    sym={t%8==0 || t%8==7,d[8*(t%8)+:8]};
                end else if (tx_end!=0 && t>=tx_end+17 && t<tx_end+25) begin
                    n=t-tx_end-17;
                    sym={n==0 || n==7,ACK0[8*n+:8]};
                end
                {rx_k[j],rx_data[8*j+:8]}=sym;
            end
            @(negedge clk);
        end
        $display("Gen1 x1 W%0d FIRST=%0d IDLE=%0d max STP=%0d END=%0d SKPs=%0d",
                 W,FIRST,IDLE,launch,tx_end,adjacent);
        for (int i=0;i<2;i++)
            $display("seq=%0d RX END=%0d Ack SDP=%0d latency=%0d limit=%0d ST",
                     i,received[i],ack[i],ack[i]-received[i],LIMIT);
        if (seen!=2 || received[0]!=PAIR-2 || received[1]!=SMALL+23 || ack[1]==0)
            $fatal(1,"reverse write or Ack missing");
        for (int i=0;i<2;i++)
            if (ack[i]-received[i]>LIMIT) $fatal(1,"Ack %0d exceeds %0d ST",i,LIMIT);
        if (!accepted || tx_end==0 || outstanding || refresh!=3 || delivered!=2 || updated!=2 ||
            |rx_tlp_valid || dpos!=0 || skips!=LAST/1280 || sets!=8+skips)
            $fatal(1,"writes=%0d updates=%0d SKPs=%0d sets=%0d",delivered,updated,skips,sets);
        if (BLOCKED ? (adjacent!=4 || ack[1]<tx_end+17) : launch<ack[1]+8)
            $fatal(1,"BLOCKED=%b STP=%0d END=%0d SKPs=%0d Ack1=%0d",BLOCKED,launch,tx_end,adjacent,ack[1]);
        $display("PASS narrow Ack");
        $finish;
    end
endmodule
