// Base 5.0 4.3.6.7, PIPE 5.1 pp117,119. Two Retimers adjust both
// Lanes alike. The local nominal half-full PHY adjusts just LANE.
// PAIR=0: one adjusted set. 1: remove the second set's last SKP.
// 2: remove the last SKP of both sets on the selected lane.
module tb_skp_packets #(parameter int W=32, G=1, LEAD=0, PAIR=1, parameter bit LANE=0, ADD=0);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    localparam int B=W/8, R=W==32 && G==1 ? 4 : 2, START=24+LEAD;
    localparam int HALF_PS=2000*B/R>>(G-1);
    // 16 TS2 symbols, 8+LEAD Idles, one or two SKP sets, eight ACK DLLPs,
    // then Idles through the last full PIPE word of the longer lane.
    localparam int PAY=44, SOS=PAIR==0 ? 4 : 8, N=16+SOS+PAY;
    localparam int LONGER=16+PAY+(PAIR!=0 ? 4 : ADD ? 7 : 2);
    localparam bit EXTEND=PAIR==0 && ADD;
    bit clk, rst_n, rx_valid, observe;
    always #(HALF_PS*1ps) clk=!clk;
    bit [5:0] state, rx_status;
    bit [1:0] rx_data_valid;
    bit [2*W-1:0] rx_data;
    bit [2*B-1:0] rx_k;
    wire [1:0] lane_error, os_valid;
    wire [7:0] os_kind, os_tail;
    wire [2*W-1:0] stream_data;
    wire [2*B-1:0] stream_k;
    wire stream_valid, rx_error;
    pcie_phy_rx #(.LANES(2),.PIPE_WIDTH(W)) rx(
        .clk,.rst_n,.state,.gen(3'(G)),.disable_scramble(1'b0),.precode(1'b0),
        .check_pattern(1'b0),.seed_index(6'b0),.rx_valid({2{rx_valid}}),.rx_data_valid,
        .rx_data,.rx_k,.rx_start_block(2'b0),.rx_header(4'b0),.rx_status,.lane_error,
        .active(2'b11),.link_width(5'd2),.lane_base(4'b0),.reversed(1'b0),.clear_runs(1'b0),
        .capture_data(observe),.framing_error(1'b0),.os_valid,.os_kind,.os_tail,.stream_valid,.stream_k,.stream_data,.rx_error);

    // Encode before clock compensation. Keep all K bits with their bytes.
    bit [8:0] plain[2][PAY], source[2];
    logic [8:0] encoded[2][N+B];
    wire [7:0] scrambled[2];
    for (genvar i=0;i<2;i++) begin
        pcie_lane_codec #(.PIPE_WIDTH(8)) tx(
            .clk,.rst_n,.idle(1'b0),.step(!rx_valid),.clear_parity(1'b0),.skp_check(4'b0),.shortened('0),
            .gen(3'(G)),.seed_index(3'd0),.disable_scramble(1'b0),.precode(1'b0),
            .start_block(1'b0),.header(2'b0),.data_k(source[i][8]),.controls(source[i]),
            .data_in(source[i][7:0]),.data_out(scrambled[i]));
    end

    int received;
    int seen[2];
    bit [1:0] trained;
    always @(posedge clk) if (observe) begin
        if ({rx_error,lane_error}!==3'b0) $fatal(1,"receiver error %b",lane_error);
        for (int i=0;i<2;i++) if (os_valid[i]) begin
            if (os_kind[4*i+:4]!== (trained[i] ? OS_SKP : OS_TS2) ||
                (os_tail[4*i+:4]!==OS_DATA && (!trained[i] || os_tail[4*i+:4]!==OS_SKP)))
                $fatal(1,"lane %0d unexpected ordered set %h/%h",i,os_kind,os_tail);
            trained[i]<=1;
            seen[i]+=int'(os_kind[4*i+:4]==OS_SKP)+int'(os_tail[4*i+:4]==OS_SKP);
        end
        if (stream_valid) begin
            if (received>=PAY) $fatal(1,"extra stream data %h",stream_data);
            for (int j=0;j<2*B;j++)
                if ({stream_k[j],stream_data[8*j+:8]}!==plain[j%2][received+j/2])
                    $fatal(1,"lane %0d symbol %0d expected %h got %h",j%2,received+j/2,
                           plain[j%2][received+j/2],{stream_k[j],stream_data[8*j+:8]});
            received<=received+B;
        end
    end

    initial begin
        bit [127:0] ts;
        bit [31:0] ack;
        bit [63:0] packet;
        int n, prefix, span;
        if (LEAD<0 || LEAD>=B) $fatal(1,"COM offset %0d out of range",LEAD);
        for (int p=0;p<8;p++) begin
            ack=ack_packet(0,12'(p));
            packet={END_K,dllp_crc(ack),ack,SDP};
            for (int j=0;j<8;j++)
                plain[j%2][8+LEAD+4*p+j/2]={j==0 || j==7,packet[8*j+:8]};
        end
        repeat(3) @(negedge clk);
        rst_n=1;
        for (int t=0;t<N+B;t++) begin
            for (int i=0;i<2;i++) begin
                ts={{10{TS2_ID}},8'd0,8'(G==1 ? 2 : 6),8'd32,8'(i),8'd0,COM};
                if (t<16) source[i]={t==0,ts[8*t+:8]};
                else if (t>=START && t<START+SOS) source[i]={1'b1,(t-START)%4==0 ? COM : SKP};
                else source[i]=t>=N ? 0 : plain[i][t<START ? t-16 : t-16-SOS];
            end
            @(posedge clk);
            for (int i=0;i<2;i++) encoded[i][t]={source[i][8],scrambled[i]};
            @(negedge clk);
        end
        observe=1; rx_valid=1;
        for (int t=0;t<LONGER;t+=B) begin
            state=t<16 ? RC_CONFIG : t<24 ? RC_IDLE : L0;
            for (int i=0;i<2;i++) begin
                // In paired mode the first set leaves one or two symbols.
                // Repeat only the final SKP symbol, which holds the LFSR.
                prefix=PAIR==0 ? 0 : PAIR==2 && i==LANE ? 1 : 2;
                span=prefix+(EXTEND ? (i==LANE ? 7 : 6) : (i==LANE ? 1 : 2));
                for (int j=0;j<B;j++) begin
                    n=t+j;
                    if (n>=START+span) n+=SOS-span;
                    else if (n>=START+prefix) n=START+SOS-4+int'(n!=START+prefix);
                    {rx_k[i*B+j],rx_data[i*W+8*j+:8]}=encoded[i][n];
                end
                rx_data_valid=2'b01<<i;
                if (i==LANE && ((t<=START+prefix && START+prefix<t+B) ||
                                (PAIR==2 && t<=START && START<t+B)))
                    rx_status[3*i+:3]=EXTEND ? 3'b001 : 3'b010;
                @(negedge clk);
                rx_data_valid=0; rx_status=0;
                repeat(R/2-1) @(negedge clk);
            end
        end
        // Leave capture enabled while the last decoded beats drain.
        rx_valid=0;
        repeat(12) @(negedge clk);
        if (received!=PAY || seen[0]!=SOS/4 || seen[1]!=SOS/4)
            $fatal(1,"received %0d symbols/lane SKPs %0d/%0d",received,seen[0],seen[1]);
        $display("PASS Gen%0d x2 W%0d lane %0d offset %0d PAIR=%0d ADD=%b, eight ACK DLLPs",G,W,LANE,LEAD,PAIR,ADD);
        $finish;
    end
endmodule
