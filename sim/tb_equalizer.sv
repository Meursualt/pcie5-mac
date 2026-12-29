module tb_equalizer #(parameter int RTT=500);
    import pcie_pkg::*;
    bit clk, rst_n, ts2, eval_done, eval_good, tx_ts1, rx_ts1;
    localparam int WAIT_NS=RTT>500 ? 500+RTT : 1000;
    logic [5:0] state;
    logic [79:0] ts;
    wire eval_req, eval_reject, accepted;
    wire [17:0] deemph;
    wire [11:0] peer_limits;
    wire [14:0] trained_presets;
    wire [30:0] eq;
    always #1 clk=!clk;

    pcie_equalizer #(.ROOT_PORT(0),.ROUND_TRIP_NS(RTT)) dut(.*,
        .local_limits(12'd0),.preset_taps(198'd0),.active(1'b1),.gen(3'd5),
        .request_eq(1'b0),.setting_error(),.preset_exchange(1'b0),.restore_eq(1'b0),.restart_eq(1'b0),
        .proposed_gen(3'd5),.pclk_rate(5'd4),.taps_ready(1'b1),.preset_gen(3'd0),
        .tx_precode(1'b1),.select_deemphasis(1'b0),.test_preset(4'd4),.run(4'd2));

    task automatic echo;
        rx_ts1=1; @(negedge clk); rx_ts1=0;
        repeat(3) @(negedge clk);
    endtask

    task automatic launch;
        tx_ts1=1; @(negedge clk); tx_ts1=0;
        repeat(WAIT_NS/4-1) echo();
        if (eval_req || !eq[2]) $fatal(1,"evaluation before the required settling window");
        repeat(64+WAIT_NS/50) @(negedge clk);
    endtask

    initial begin
        state=DET_QUIET; ts=0;
        repeat (2) @(negedge clk);
        rst_n=1; state=EQ0;
        ts[49:48]=1; ts[61:56]=38; ts[69:64]=14;
        @(negedge clk);
        if (peer_limits!=={6'd14,6'd38}) $fatal(1,"wrong received limits");
        state=EQ1;
        #1;
        if (eq[13:8]!=40 || eq[21:16]!=12 || eq[14]!=1) $fatal(1,"FS/LF advertisement");
        @(negedge clk);
        state=EQ2;
        ts[49:48]=2; ts[54:51]=4;
        // An existing run is visible before the first TS1 actually goes
        // out. Once the wire is quiet it must never count as a new echo.
        repeat(WAIT_NS+32) @(negedge clk);
        if (eval_req) $fatal(1,"evaluated a request before transmission");
        launch();
        if (eval_req) $fatal(1,"stale TS1 after settling");
        echo();
        if (eval_req) $fatal(1,"evaluated only one new echo");
        echo();
        if (!eval_req) $fatal(1,"two new echoes ignored");
        eval_done=1;
        @(negedge clk);
        eval_done=0;
        if (accepted || eval_req || eq[6:3]!=5 || !eq[7]) $fatal(1,"bad candidate retained");
        ts[54:51]=5; ts[78]=1;
        launch();
        if (eq[6:3]!=5) $fatal(1,"stale rejection advanced preset");
        echo(); echo();
        if (eq[6:3]!=4 || eval_req) $fatal(1,"missing reevaluation of last valid preset");
        ts[54:51]=4; ts[78]=0;
        launch(); echo(); echo();
        if (!eval_req) $fatal(1,"no reevaluation");
        eval_done=1; @(negedge clk); eval_done=0;
        if (eq[6:3]!=6 || eval_req) $fatal(1,"retried rejected preset");
        ts[54:51]=6;
        launch(); echo(); echo();
        if (!eval_req) $fatal(1,"no evaluation on accepted preset");
        eval_good=1; eval_done=1;
        @(negedge clk);
        if (!accepted || eval_req || eq[2]) $fatal(1,"positive feedback or interval release");

        state=EQ3; ts[49:48]=3; ts[55]=1; ts[54:51]=7;
        @(negedge clk);
        if (deemph!=={6'd8,6'd28,6'd4} || eq[30] || eq[2]) $fatal(1,"P7");
        ts[54:51]=11;
        @(negedge clk);
        if (!eq[30] || eq[6:3]!=11 || deemph!=={6'd8,6'd28,6'd4}) $fatal(1,"reserved preset");
        ts[55]=0; ts[61:56]=3; ts[69:64]=30; ts[77:72]=7;
        @(negedge clk);
        if (eq[30] || deemph!=={6'd7,6'd30,6'd3}) $fatal(1,"legal coefficients");
        ts[69:64]=29;
        @(negedge clk);
        if (!eq[30] || eq[21:16]!=29 || deemph!=={6'd7,6'd30,6'd3}) $fatal(1,"invalid FS");
        $display("PASS equalization: failed evaluation, rejection, preset change, illegal FIR and limits");
        $finish;
    end
    initial #30000 $fatal(1,"equalization timeout");
endmodule
