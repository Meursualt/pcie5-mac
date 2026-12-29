`timescale 1fs/1fs
// Base 5.0 4.2.6.4.2. DIV is the number of PCLKs per PIPE data word.
module tb_eq_window #(parameter int G=5, RTT=1290, W=32, DIV=1, parameter bit ROOT=0, SLOW=0);
    import pcie_pkg::*;
    localparam int RATE=G+1-$clog2(W/8)+$clog2(DIV);
    localparam time PERIOD=(SLOW ? 1020300 : 984700)*16 >> RATE;
    localparam bit EARLY=G==5 && W==32 && RTT==1290 && !SLOW;
    localparam time HOLD=(RTT>500 ? RTT+500 : 1000)*64'd1000000;
    bit clk, rst_n, tx_ts1, step, start_block, eval_done;
    bit [W-1:0] word_in;
    bit [5:0] state=DET_QUIET;
    wire os_valid, ts2, eval_req, accepted;
    wire [3:0] os_kind, run;
    wire [79:0] ts, last;
    wire [30:0] eq;
    time launched;
    // The 4 GHz corner has an odd number of femtoseconds per period.
    always begin
        #(PERIOD/2) clk=1;
        #(PERIOD-PERIOD/2) clk=0;
    end
    pcie_os_rx #(.PIPE_WIDTH(W)) parser(.shortened('0),.extended(1'b0),.clk,.rst_n,.idle(1'b0),.step,.symbol_error(1'b0),.gen(G[2:0]),
        .start_block,.header(pcie_pkg::HDR_OS),.data_in(word_in),.raw(word_in),
        .data_k({W/8{1'b0}}),.os_valid,.os_kind,.ts);
    pcie_ts_watch #(.PIPE_WIDTH(W)) watch(.clk,.rst_n,.clear(1'b0),.legacy(1'b0),.check_retimers(1'b0),
        .state,.os_valid,.os_kind,.ts,.inverted(1'b0),.pad_link(1'b0),.pad_lane(1'b0),
        .keep({W/8{1'b0}}),.run,.ts2,.last);
    pcie_equalizer #(.ROOT_PORT(ROOT),.ROUND_TRIP_NS(RTT)) tuner(
        .clk,.rst_n,.state,.active(1'b1),.gen(G[2:0]),.proposed_gen(G[2:0]),.taps_ready(1'b1),.preset_gen(3'd0),
        .pclk_rate(5'(RATE)),.tx_precode(1'b0),.select_deemphasis(1'b0),
        .test_preset(4'd4),.preset_taps(198'b0),.local_limits(12'b0),
        .ts(last),.ts2,.run,.tx_ts1,.rx_ts1(os_valid && os_kind==pcie_pkg::OS_TS1),
        .eval_done,.eval_good(1'b0),.request_eq(1'b0),.preset_exchange(1'b0),
        .restore_eq(1'b0),.restart_eq(1'b0),.eq,.eval_req,.accepted);

    task automatic echo;
        logic [127:0] block;
        block={{6{TS1_ID}},80'd0};
        block[7:0]=TS1; block[49:48]=ROOT ? 3 : 2;
        block[54:51]=4; block[69:64]=40; block[79]=^block[78:48];
        for (int j=0;j<128/W;j++) begin
            step=1; start_block=j==0; word_in=block[W*j+:W]; @(negedge clk);
            step=0;
            if (j==128/W-1) begin
                if (!os_valid || os_kind!=OS_TS1) $fatal(1,"TS1 decode");
                // The watcher has not yet clocked this completed block.
                if (eval_req) $fatal(1,"evaluation before two full TS1s");
            end
            repeat(DIV-1) @(negedge clk);
        end
    endtask
    task automatic launch;
        tx_ts1=1; @(posedge clk); launched=$time;
        @(negedge clk); tx_ts1=0;
    endtask
    initial begin
        time duration;
        repeat(2) @(negedge clk); rst_n=1; state=ROOT ? EQ3 : EQ2;
        // PIPE 5.1 8.26. Place the first fresh echo at block W/2.
        repeat(W/2-2-(EARLY ? 2 : 0)) echo();
        repeat(1100) @(negedge clk);
        if (eval_req || eq[6:3]!=4) $fatal(1,"preset changed before transmit");
        launch();
        if (EARLY) begin
            while ($time-launched+16ns<HOLD) @(negedge clk);
            echo(); echo(); repeat(2) @(negedge clk);
            if (eval_req) $fatal(1,"evaluation after %0t fs, minimum %0t fs",$time-launched,HOLD);
        end
        // Start one TS1 just before the settling boundary.
        while ($time-launched+PERIOD*3/2<HOLD) @(negedge clk);
        if (eq[6:3]!=4) $fatal(1,"candidate expired before %0t fs",HOLD);
        echo();
        // At the long-period corner allow the clock guard to finish.
        #(100ns+(SLOW ? HOLD*37/1000 : 0)); @(negedge clk);
        echo(); repeat(DIV) @(negedge clk); // Header compensation slot.
        if (eval_req || eq[6:3]!=4) $fatal(1,"straddling TS1 counted");
        echo(); repeat(2) @(negedge clk);
        if (!eval_req || accepted) $fatal(1,"missing evaluation");
        eval_done=1; @(negedge clk); eval_done=0;
        if (eq[6:3]!=5 || eval_req) $fatal(1,"failed score");
        launch();
        wait(eq[6:3]==6);
        duration=$time-launched;
        if (duration<HOLD || duration>=2ms || eval_req) $fatal(1,"retry after %0t fs",duration);
        $display("PASS RP=%b Gen%0d W=%0d DIV=%0d RTT=%0d ns slow=%b retry=%0t fs",
                 ROOT,G,W,DIV,RTT,SLOW,duration);
        $finish;
    end
    initial #3ms $fatal(1,"candidate stalled");
endmodule
