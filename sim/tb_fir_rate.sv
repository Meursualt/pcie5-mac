// Distinct Gen2 and Gen3 requests, with a new target while the
// earlier three-register group is still owned by the message bus.
module tb_fir_rate #(parameter bit DYNAMIC=0);
    timeunit 1ps;
    timeprecision 1ps;
    bit clk, rst_n, rate_ready;
    bit [2:0] gen=1;
    bit [4:0] pclk_rate=0;
    bit [17:0] deemph=1;
    wire [7:0] m2p,p2m;
    wire [197:0] table_taps;
    wire ready,limits_ready;
    always #(7880>>pclk_rate) clk=!clk;
    pcie_pipe_bus #(.DYNAMIC_PRESETS(DYNAMIC)) bus(
        .tx_eq_phase(1'b0),
        .clk,.rst_n,.phy_status(1'b0),.m2p,.p2m,.deemph,.gen,.rate_ready,.pclk_rate,
        .presets_ready(ready),.preset_taps(table_taps),.peer_limits(12'b0),
        .align_blocks(gen>=3),.polarity(1'b0),.elastic_reset(1'b0),.tx_margin(3'b0),
        .eval_req(1'b0),.eval_phase(1'b0),.eval_reject(1'b0),.margin_control(12'b0));
    pipe_sideband #(.DYNAMIC_PRESETS(DYNAMIC)) phy(
        .clk,.rst_n,.gen,.link_up(1'b1),.m2p,.p2m,.limits_ready);
    time last_commit;
    bit [17:0] committed=1;
    int writes=0;
    localparam logic [17:0] P4=DYNAMIC ? {6'd0,6'd32,6'd0} : {6'd0,6'd40,6'd0};
    localparam logic [17:0] P6=DYNAMIC ? {6'd0,6'd28,6'd4} : {6'd0,6'd35,6'd5};
    wire [17:0] group_taps={m2p[5:0],phy.taps[11:0]};
    always @(posedge clk) begin
        if (!rate_ready && phy.phase==0 && (m2p[7:4]==1 || m2p[7:4]==2))
            $fatal(1,"Gen%0d MAC write %h before handover",gen,m2p);
        if (phy.phase==2 && phy.commit && phy.addr==12'h404) begin
            if (gen==3 && group_taps!==(writes==1 ? P4 : P6))
                $fatal(1,"Gen3 FIR group %0d committed %h",writes,group_taps);
            last_commit<=$time;
            committed<=group_taps;
            writes<=writes+1;
        end
    end
    task automatic check(input int ns, count);
        @(negedge clk);
        while (!ready) @(negedge clk);
        if (committed!==deemph || writes!=count || $time-last_commit<ns*1ns)
            $fatal(1,"Gen%0d taps %h expected %h, commits %0d wait %0t ps",
                   gen,committed,deemph,writes,$time-last_commit);
        $display("Gen%0d %h commit to ready %0t ps",gen,committed,$time-last_commit);
    endtask
    initial begin
        repeat(2) @(negedge clk); rst_n=1;
        @(negedge clk); gen=2; deemph=0;
        repeat(3) @(negedge clk); pclk_rate=1; rate_ready=1;
        check(128,1);
        gen=3; rate_ready=0;
        repeat(3) @(negedge clk); pclk_rate=3;
        wait(limits_ready); @(negedge clk); rate_ready=1;
        if (DYNAMIC) wait(phy.queries==11);
        @(negedge clk); deemph=DYNAMIC ? table_taps[4*18+:18] : P4;
        wait(phy.phase==2 && phy.addr==12'h402);
        @(negedge clk); deemph=DYNAMIC ? table_taps[6*18+:18] : P6;
        check(256,3);
        gen=1; rate_ready=0; deemph=1;
        repeat(3) @(negedge clk); pclk_rate=0; rate_ready=1;
        check(0,4);
        $display("PASS FIR handover dynamic=%b",DYNAMIC);
        $finish;
    end
    initial #30us $fatal(1,"timeout Gen%0d",gen);
endmodule
