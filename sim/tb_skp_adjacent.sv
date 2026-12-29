// PIPE 5.1 pp117,119. Match a local SKP correction to the right
// ordered set when several COMs share one 32-bit Gen1/2 transfer.
module tb_skp_adjacent #(parameter int G=1);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    localparam int R=G==1 ? 4 : 2;
    localparam logic [127:0] T2={{10{TS2_ID}},8'd0,8'(G==1 ? 2 : 6),8'd32,8'd0,8'h17,COM};
    localparam logic [127:0] T1={{10{TS1_ID}},T2[47:0]};
    localparam logic [127:0] EXTRA={T1[127:32],8'd33,T1[23:0]};
    bit clk, rst_n, rx_valid, rx_data_valid;
    always #2 clk=!clk; // 250 MHz
    bit [31:0] rx_data;
    bit [3:0] rx_k;
    bit [2:0] rx_status;
    bit [5:0] state, target;
    wire os_valid, rx_error, lane_error, stream_valid, ts2;
    wire [3:0] os_kind, os_tail, run, stream_k;
    wire [79:0] last_ts;
    wire [31:0] stream_data;
    pcie_phy_rx #(.LANES(1),.PIPE_WIDTH(32)) dut(
        .clk,.rst_n,.state,.gen(3'(G)),.disable_scramble(1'b1),
        .precode(1'b0),.check_pattern(1'b0),.seed_index(3'd0),.rx_valid,.rx_data_valid,
        .rx_data,.rx_k,.rx_status,.rx_start_block(1'b0),.rx_header(2'b0),
        .active(1'b1),.link_width(5'd1),.lane_base(4'b0),.reversed(1'b0),.clear_runs(1'b0),
        .capture_data(state!=pcie_pkg::PM_WAIT),.framing_error(1'b0),.os_valid,.os_kind,.os_tail,
        .ts2,.last_ts,.run,.stream_valid,.stream_data,.stream_k,.rx_error,.lane_error);

    int pos, twos, ones, skips, faults, exits, idles;
    bit [3:0] expected_run;
    bit [79:0] expected_ts;
    task automatic observe(input logic [3:0] kind);
        case (kind)
            OS_TS2: begin
                if (ones || exits || twos>=(target==RC_CONFIG ? 4 : 2)) $fatal(1,"extra TS2");
                twos++;
                expected_run=4'(faults ? twos-2 : twos);
                expected_ts=T2[79:0];
            end
            OS_TS1: begin
                if (target==PM_WAIT || twos!=(target==L0 ? 2 : 4) || ones>(target==L0 ? 1 : 0))
                    $fatal(1,"unexpected TS1");
                ones++;
                expected_run=4'(ones);
                expected_ts=target==L0 && ones==1 ? T1[79:0] : EXTRA[79:0];
            end
            OS_SKP,OS_BAD: begin
                if (twos!=2 || ones || exits) $fatal(1,"SKP or fault outside gap");
                if (kind==OS_BAD) faults++; else skips++;
            end
            OS_EIOS: begin
                if (target!=PM_WAIT || skips!=1) $fatal(1,"unexpected EIOS");
                exits++;
            end
            default: $fatal(1,"unexpected event %h",kind);
        endcase
    endtask
    always @(posedge clk) if (rst_n) begin
        // The watcher registers each parser event on the preceding edge.
        if (expected_run!=0 && (run!==expected_run || ts2!==(ones==0) || last_ts!==expected_ts))
            $fatal(1,"TS2=%0d TS1=%0d run %0d expected %0d fields %h",twos,ones,run,expected_run,last_ts);
        expected_run=0;
        if (stream_valid) begin
            if (target!=L0 || idles>=2 || {stream_k,stream_data}!==0) $fatal(1,"payload leak");
            idles++;
        end
        if (os_valid) begin
            observe(os_kind);
            if (os_tail!=OS_DATA) observe(os_tail);
        end
        if ({lane_error,rx_error}!=={2{os_valid && (os_kind==OS_BAD || os_tail==OS_BAD)}})
            $fatal(1,"fault mismatch on %h/%h",os_kind,os_tail);
    end

    task automatic put(input bit [7:0] value, input bit k);
        rx_data[8*pos+:8]=value; rx_k[pos]=k; pos++;
        if (pos==4) begin
            pos=0; rx_data_valid=1;
            @(negedge clk); rx_data_valid=0; rx_status=0;
            repeat(R-1) @(negedge clk);
        end
    endtask
    task automatic training(input bit [127:0] ts);
        for (int j=0;j<16;j++) put(ts[8*j+:8],j==0);
    endtask
    task automatic skip(input int n, input bit [2:0] status);
        if (status!=0) rx_status=status;
        put(COM,1);
        repeat(n) put(SKP,1);
    endtask
    task automatic trial(input int n, input bit [2:0] status, input int second=-1,
                         input bit [2:0] status2=0, input bit bad=0, input bit [5:0] mode=RC_CONFIG);
        twos=0; ones=0; skips=0; faults=0; exits=0; idles=0;
        target=mode; state=RC_CONFIG; rx_valid=1;
        repeat(2) training(T2);
        if (mode==L0) begin state=RC_IDLE; repeat(8) put(0,0); end
        state=mode;
        skip(n,status);
        if (second>=0) skip(second,status2);
        if (mode==PM_WAIT) begin
            // K-SDP replaces IDL1. COM and the two other IDLs qualify.
            put(COM,1); put(SDP,1); repeat(2) put(IDL,1);
            if (G==2) begin put(COM,1); repeat(3) put(IDL,1); end
            repeat(18) put(0,0);
        end else begin
            if (mode==L0) training(T1);
            else repeat(2) training(T2);
            // A distinct TS1 and a partial prefix exercise the last
            // watcher update as the delayed lane drains after loss of lock.
            training(EXTRA);
            for (int j=0;j<4 || pos!=0;j++) put(EXTRA[8*j+:8],j==0);
        end
        rx_valid=0; repeat(6) @(negedge clk);
        if (twos!=(mode==RC_CONFIG ? 4 : 2) || ones!=(mode==L0 ? 2 : mode==PM_WAIT ? 0 : 1) ||
            (mode==L0 && idles!=2) ||
            exits!=(mode==PM_WAIT ? G : 0) || faults!=int'(bad) || skips!=(second>=0 ? 2 : 1))
            $fatal(1,"Gen%0d state%0d SKP %0d/%0d TS2=%0d TS1=%0d SKP=%0d bad=%0d EIOS=%0d",
                   G,mode,n,second,twos,ones,skips,faults,exits);
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1; @(negedge clk);
        trial(1,0);
        trial(0,2);        // COM COM Link Lane
        trial(1,2);        // COM SKP COM Link
        trial(1,0,1);      // two short sets in one word
        trial(0,2,1);
        trial(1,0,0,2);
        trial(6,1);
        trial(6,1,6,0,1);  // the next set has no local insertion
        trial(7,1,-1,0,1);
        trial(0,2,0,2);    // COM COM COM Link
        trial(1,2,-1,0,0,L0);
        trial(1,2,-1,0,0,PM_WAIT);
        $display("PASS Gen%0d W32 adjacent SKP, TS2 continuity, L0 TS1 and PM EIOS",G);
        $finish;
    end
endmodule
