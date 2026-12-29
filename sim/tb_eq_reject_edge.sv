// A successful PHY score arrives on the second rejecting TS1. Check that
// the equalizer withholds acceptance from the LTSSM on that edge.
module tb_eq_reject_edge #(parameter int G=5, parameter bit ROOT=0);
    import pcie_pkg::*;
    bit clk, rst_n, tx_ts1, rx_ts1, eval_done;
    bit [5:0] state=DET_QUIET;
    bit [79:0] source;
    wire [79:0] last;
    wire [3:0] run;
    wire ts2, eval_req, eval_reject, accepted;
    wire [30:0] eq;
    always #1 clk=!clk;
    pcie_ts_watch watch(
        .clk,.rst_n,.clear(1'b0),.legacy(1'b0),.check_retimers(1'b0),.state,
        .os_valid(rx_ts1),.inverted(1'b0),.pad_link(1'b0),.pad_lane(1'b0),
        .os_kind(pcie_pkg::OS_TS1),.ts(source),.keep(4'b0),.run,.ts2,.last);
    pcie_equalizer #(.ROOT_PORT(ROOT)) tuner(
        .clk,.rst_n,.state,.active(1'b1),.gen(G[2:0]),.proposed_gen(G[2:0]),.taps_ready(1'b1),.preset_gen(3'b0),
        .pclk_rate(5'(G-1)),.tx_precode(1'b0),.select_deemphasis(1'b0),
        .test_preset(4'd4),.preset_taps(198'b0),.local_limits(12'b0),
        .ts(last),.ts2,.run,.tx_ts1,.rx_ts1,.eval_done,.eval_good(1'b1),
        .request_eq(1'b0),.preset_exchange(1'b0),.restore_eq(1'b0),.restart_eq(1'b0),
        .eq,.eval_req,.eval_reject,.accepted);
    task automatic echo(input bit [3:0] p, input bit nack, extend, score);
        source[49:48]=ROOT ? 3 : 2;
        source[54:51]=p;
        source[61:56]=p==5 ? 4 : 0;
        source[63]=extend && G>=4;
        source[69:64]=p==5 ? 36 : 40;
        source[78]=nack;
        source[79]=^source[78:48];
        rx_ts1=1; eval_done=score;
        @(negedge clk); rx_ts1=0; eval_done=0;
        if (score && (accepted || !eval_reject))
            $fatal(1,"RP=%b Gen%0d double reject lost: accepted=%b reject=%b",ROOT,G,accepted,eval_reject);
        repeat(3) @(negedge clk);
    endtask
    task automatic launch(input bit [3:0] p);
        tx_ts1=1; @(negedge clk); tx_ts1=0;
        repeat(65<<(G-1)) @(negedge clk);
        repeat(2) echo(p,0,p==4,0);
        if (!eval_req || accepted) $fatal(1,"missing P%0d evaluation",p);
    endtask
    initial begin
        repeat(2) @(negedge clk); rst_n=1;
        state=ROOT ? EQ3 : EQ2;
        launch(4);
        // Two rejects with a different preset and one matching reject
        // leave the evaluation in flight. Only the second match counts.
        repeat(2) echo(5,1,1,0);
        echo(4,1,0,0);
        if (!eval_req || eq[6:3]!=4 || accepted) $fatal(1,"premature reject");
        echo(4,1,0,1);
        if (accepted || eval_req || eq[6:3]!=5) $fatal(1,"failed to advance from P4");
        launch(5); eval_done=1; @(negedge clk); eval_done=0;
        if (!accepted || eval_req || eq[6:3]!=5) $fatal(1,"lost new score");
        $display("PASS RP=%b Gen%0d P4 double reject at FOM completion, P5 accepted",ROOT,G);
        $finish;
    end
endmodule
