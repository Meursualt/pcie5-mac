// PIPE 5.1 sections 7.1.16-17. Observe the remote FS/LF pair at the
// PHY when returning to an already trained rate without another EQ1.
module tb_pipe_peer_limits;
    import pcie_pkg::*;
    bit clk, rst_n;
    bit [2:0] gen=1;
    bit [5:0] state=DET_QUIET;
    bit [3:0] run;
    bit [79:0] ts;
    wire [11:0] peer_limits;
    wire [7:0] m2p;
    wire presets_ready;
    bit [7:0] p2m;
    always #5 clk=!clk;
    pcie_equalizer lane(.clk,.rst_n,.active(1'b1),.state,.gen,.proposed_gen(gen),
        .taps_ready(presets_ready),.preset_gen(3'd0),.pclk_rate(5'd4),.tx_precode(1'b0),.select_deemphasis(1'b0),
        .test_preset(4'd0),.preset_taps(198'd0),.local_limits(12'd0),.ts,.ts2(1'b0),
        .tx_ts1(1'b0),.rx_ts1(1'b0),.run,.eval_done(1'b0),.eval_good(1'b0),
        .request_eq(1'b0),.preset_exchange(1'b0),.restore_eq(1'b0),.restart_eq(1'b0),.peer_limits);
    pcie_pipe_bus bus(.presets_ready,.clk,.rst_n,.phy_status(1'b0),.gen,.pclk_rate(5'd4),
        .tx_eq_phase(state==EQ3),
        .rate_ready(1'b1),.p2m,.m2p,.polarity(1'b0),.align_blocks(1'b0),.eval_req(1'b0),
        .eval_reject(1'b0),.eval_phase(1'b0),.deemph(18'd1),.peer_limits,
        .tx_margin(3'd0),.margin_control(12'd0),.elastic_reset(1'b0));

    // Only the peer limit pair changes in this scenario.
    bit [11:0] at_phy;
    bit [47:0] group;
    always @(negedge clk) if (m2p) begin
        for (int i=5;i>=0;i--) begin
            group[8*i+:8]=m2p;
            @(negedge clk);
        end
        if (group[47:32]!==16'h1406 || group[23:8]!==16'h2407)
            $fatal(1,"bad FS/LF pair %h",group);
        at_phy={group[5:0],group[29:24]};
        p2m=8'h50; @(negedge clk); p2m=0;
    end
    task automatic select_rate(input logic [2:0] rate_gen, input bit train,
                               input logic [5:0] fs,lf);
        state=train ? EQ1 : RC_LOCK;
        gen=rate_gen; run=train ? 2 : 0;
        ts[49:48]=1; ts[61:56]=train ? fs : 0; ts[69:64]=train ? lf : 0;
        repeat(20) @(negedge clk);
        if (at_phy!=={lf,fs}) $fatal(1,"Gen%0d FS/LF %0d/%0d expected %0d/%0d",
            gen,at_phy[5:0],at_phy[11:6],fs,lf);
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1; repeat(2) @(negedge clk);
        select_rate(3,1,40,12);
        select_rate(4,1,44,14);
        select_rate(5,1,48,16);
        select_rate(3,0,40,12);
        select_rate(4,0,44,14);
        select_rate(4,1,42,12);
        select_rate(5,0,48,16);
        select_rate(4,0,42,12);
        state=DET_QUIET; gen=1; repeat(12) @(negedge clk);
        select_rate(3,0,0,0);
        $display("PASS PIPE FS/LF: Gen3/4/5 restore, same-rate update and new link");
        $finish;
    end
endmodule
