// Gen2 x2 W32. Inject PIPE skew for a queue capacity test, not a wire
// skew allowance. Each lane runs continuously from its first valid word.
// MODE 0 fills then pops, 1 overflows, 2 loses both lanes, 3 loses only lane 1.
module tb_skp_limit #(parameter int MODE=0);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    bit clk, rst_n, clear_runs;
    always #4 clk=!clk;
    bit [5:0] state, rx_status;
    bit [1:0] rx_valid;
    bit [63:0] rx_data;
    bit [7:0] rx_k;
    wire [1:0] os_valid, lane_error, buffer_fault, symbol_lock;
    wire [7:0] os_kind, os_tail, run, stream_k;
    wire [159:0] last_ts;
    wire [63:0] stream_data;
    wire stream_valid, rx_error;
    pcie_phy_rx #(.LANES(2),.PIPE_WIDTH(32)) rx(
        .clk,.rst_n,.state,.gen(3'd2),.disable_scramble(1'b1),.precode(1'b0),
        .check_pattern(1'b0),.seed_index(6'b0),.rx_valid,.rx_data_valid(2'b11),
        .rx_data,.rx_k,.rx_status,.rx_start_block(2'b0),.rx_header(4'b0),
        .active(2'b11),.link_width(5'd2),.lane_base(4'b0),.reversed(1'b0),.clear_runs,
        .capture_data(rst_n),.framing_error(1'b0),.os_valid,.os_kind,.os_tail,.lane_error,
        .buffer_fault,.symbol_lock,.last_ts,.run,.stream_valid,.stream_k,.stream_data,.rx_error);

    localparam bit over=MODE==1, orphan=MODE>=2;
    initial begin
        bit [127:0] ts1[2], ts2, rotated;
        int skew, n, beats, sets;
        bit [1:0] skipped;
        bit fault;
        skew=orphan ? 0 : over ? 5 : 4;
        beats=0; skipped=0; sets=0;
        rst_n=0; rx_valid=0;
        repeat(3) @(negedge clk);
        rst_n=1;
        // t=0 is lane 1's [COM SKP COM Link]. Lane 0's first TS1
        // reports at skew+11, releasing the comparison one clock later.
        for (int t=-44;t<(orphan ? 32 : 64);t++) begin
            state=t<skew-12 ? RC_CONFIG : t< -4 ? RC_IDLE : orphan || t<skew+12 ? L0 :
                  t<25 ? RC_EXIT : RC_LOCK;
            clear_runs=!orphan && (t==skew+11 || t==24);
            for (int i=0;i<2;i++) begin
                n=t-(i==0 ? skew : 0);
                rx_valid[i]=n>=-44;
                ts1[i]={{10{TS1_ID}},8'h08,8'h06,8'd32,8'(i),8'h15,COM};
                ts2={{10{TS2_ID}},ts1[i][47:0]};
                // Eight TS2s, 48 Idles, one shortened SKP and TS1s
                // starting at byte two of every fourth PIPE word.
                rotated={ts1[i][111:0],ts1[i][127:112]};
                rx_status[3*i+:3]=n==0 ? 3'b010 : 0;
                rx_data[32*i+:32]=n< -12 ? ts2[32*n[1:0]+:32] : n<0 ? 0 :
                    n==0 ? {ts1[i][15:0],SKP,COM} : rotated[32*n[1:0]+:32];
                rx_k[4*i+:4]=n< -12 ? 4'(n[1:0]==0) : n<0 ? 0 :
                    n==0 ? 4'b0111 : n[1:0]==0 ? 4'b0100 : 0;
            end
            if (orphan) begin
                // Lane 0 never sees K.COM. Leave the receiver in L0
                // while lane 1 loses lock behind a complete TS1.
                rx_k[3:0]=0; rx_status[2:0]=0;
                if (t>=0) rx_data[31:0]=0;
                if (t>=8) rx_valid=2'(MODE==3);
            end
            @(posedge clk);
            // Sample before the seventeenth write. The in-limit case
            // pops at this same edge. A blocked queue faults at t=17.
            if (!orphan && t==16 && rx.lane[1].compensation.parallel.count!==5'd16)
                $fatal(1,"skew=%0d did not reach 64 symbols",skew);
            fault=over && t==17;
            if ({rx_error,lane_error,buffer_fault}!=={fault,fault,3'b000})
                $fatal(1,"skew=%0d t=%0d RX=%b lanes=%b buffer=%b",skew,t,rx_error,lane_error,buffer_fault);
            if (!orphan && t>=0 && symbol_lock!==(over && t>=17 && t<=25 ? 2'b01 : 2'b11))
                $fatal(1,"skew=%0d t=%0d lock=%b",skew,t,symbol_lock);
            if (stream_valid) begin
                if (orphan || beats>=12 || {stream_k,stream_data}!==0) $fatal(1,"data leaked at t=%0d",t);
                beats++;
            end
            if (orphan) begin
                if (os_valid[0] || (t==8 && symbol_lock!=={1'b1,MODE==3}))
                    $fatal(1,"unexpected reference event or candidate lost at t=%0d",t);
                if (os_valid[1]) begin
                    if (sets>=10 || (sets>=8 && t<8) || os_tail[7:4]!==OS_DATA ||
                        os_kind[7:4]!==(sets<8 ? OS_TS2 : sets==8 ? OS_SKP : OS_TS1))
                        $fatal(1,"orphan event %0d at t=%0d",sets,t);
                    sets++;
                end
            end else for (int i=0;i<2;i++) if (t>=0) begin
                // On overflow the first intact COM after RC_LOCK arrives
                // at t=28. Its TS1 cannot report before t=33.
                n=i==0 ? skew+11 : over ? 33 : 22;
                if (os_valid[i] && os_kind[4*i+:4]==OS_SKP) begin
                    if (skipped[i] || t!=n-4 || (over && i==1)) $fatal(1,"unexpected SKP lane %0d t=%0d",i,t);
                    skipped[i]=1;
                end else if (os_valid[i] && os_kind[4*i+:4]!=OS_TS1)
                    $fatal(1,"unexpected event lane %0d t=%0d",i,t);
                if ((os_valid[i] && os_kind[4*i+:4]==OS_TS1)!==(t>=n && (t-n)%4==0) ||
                    os_tail[4*i+:4]!==OS_DATA)
                    $fatal(1,"TS1 sequence lane %0d t=%0d",i,t);
            end
            @(negedge clk);
        end
        if (orphan) begin
            if (sets!=10 || symbol_lock!==2'(MODE==3) || last_ts[159:80]!==ts1[1][79:0])
                $fatal(1,"orphan events=%0d lock=%b last=%h",sets,symbol_lock,last_ts[159:80]);
        end else if (beats!=12 || skipped!=={!over,1'b1} || run!==8'h88 ||
            last_ts!=={ts1[1][79:0],ts1[0][79:0]})
            $fatal(1,"skew=%0d Idle=%0d SKP=%b run=%h",skew,beats,skipped,run);
        $display("PASS Gen2 x2 W32 SKP queue MODE=%0d",MODE);
        $finish;
    end
endmodule
