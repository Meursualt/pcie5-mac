// Exercise TS1 qualification, the per-lane requester and real PIPE writes together.
module tb_eq_feedback #(parameter bit ROOT=0, parameter int G=5, MODE=1);
    import pcie_pkg::*;
    // Modes 0/1 inject conflicting P5 responses with high/low FOM.
    // Mode 2 models a reduced-swing partner that rejects unsupported P7.
    localparam bit LOW=MODE==1, TIMEOUT=MODE==2;
    localparam int LAST=TIMEOUT ? 6 : 4;
    bit clk, rst_n, tx_ts1, rx_ts1;
    bit [5:0] state=DET_QUIET;
    bit [79:0] source;
    wire [79:0] last;
    wire [3:0] run;
    wire ts2, eval_req, eval_reject, eval_good, eval_done, accepted;
    wire [7:0] m2p, p2m;
    wire presets_ready;
    wire [30:0] eq;
    wire [17:0] deemph;
    wire [11:0] peer_limits;
    localparam logic [4:0] RATE=5'(G-1);
    always #1 clk=!clk;

    pcie_ts_watch watch(
        .clk,.rst_n,.clear(1'b0),.legacy(1'b0),.check_retimers(1'b0),.state,
        .os_valid(rx_ts1),.inverted(1'b0),.pad_link(1'b0),.pad_lane(1'b0),
        .os_kind(pcie_pkg::OS_TS1),.ts(source),.keep(4'b0),.run,.ts2,.last);
    pcie_equalizer #(.ROOT_PORT(ROOT)) tuner(
        .clk,.rst_n,.state,.active(1'b1),.gen(G[2:0]),.proposed_gen(G[2:0]),.taps_ready(presets_ready),.preset_gen(3'b0),
        .pclk_rate(RATE),.tx_precode(1'b0),.select_deemphasis(1'b0),
        .test_preset(4'd4),.preset_taps(198'b0),.local_limits(12'b0),
        .ts(last),.ts2,.run,.tx_ts1,.rx_ts1,.eval_done,.eval_good,
        .request_eq(1'b0),.preset_exchange(1'b0),.restore_eq(1'b0),.restart_eq(1'b0),
        .eq,.eval_req,.eval_reject,.accepted,.deemph,.peer_limits);
    pcie_pipe_bus bus(.presets_ready,
        .tx_eq_phase(ROOT ? state==EQ2 : state==EQ3),
        .clk,.rst_n,.phy_status(1'b0),.rate_ready(1'b1),.gen(G[2:0]),.pclk_rate(RATE),
        .m2p,.p2m,.deemph,.peer_limits,.eval_req,.eval_reject,.eval_good,.eval_done,
        .eval_phase(ROOT ? state==EQ3 : state==EQ2),.polarity(1'b0),
        .align_blocks(1'b0),.elastic_reset(1'b0),.tx_margin(3'd0),.margin_control(12'd0));
    pipe_sideband #(.REJECT_EVALS(LOW || TIMEOUT ? 3 : 1)) phy(
        .clk,.rst_n,.gen(G[2:0]),.link_up(1'b1),.m2p,.p2m);

    logic [23:0] writes;
    always @(posedge clk)
        if (phy.phase==2 && phy.commit && phy.addr==6)
            writes<={writes[15:0],m2p};

    task automatic echo(input bit nack);
        source[78]=nack;
        source[79]=^source[78:48];
        rx_ts1=1; @(negedge clk); rx_ts1=0;
    endtask

    task automatic launch(input bit [3:0] p);
        if (eq[6:3]!==p || accepted) $fatal(1,"expected P%0d, got P%0d",p,eq[6:3]);
        tx_ts1=1; @(negedge clk); tx_ts1=0;
        source[54:51]=p;
        if (p==7) begin
            // The second rejecting TS1 reaches the watcher at the 100 us cutoff.
            repeat((6250<<RATE)-5) @(negedge clk);
        end else begin
            source[61:56]=p==4 ? 0 : p-1;
            source[69:64]=40-source[61:56];
            repeat(65<<RATE) @(negedge clk);
            echo(0); repeat(3) @(negedge clk); echo(0);
            wait(p2m==8'h50); @(negedge clk);
        end
    endtask

    initial begin
        repeat(2) @(negedge clk); rst_n=1;
        state=ROOT ? EQ3 : EQ2;
        source[49:48]=ROOT ? 3 : 2; @(negedge clk);
        for (int p=4;p<=LAST;p++) begin
            launch(4'(p));
            wait(eval_done); @(negedge clk);
            if (!TIMEOUT) echo(1); // One reject alone still permits advancing.
            @(negedge clk);
        end
        launch(4'(LAST+1));
        echo(1);
        if (TIMEOUT) repeat(3) @(negedge clk);
        else begin wait(eval_done); @(negedge clk); end
        if (eval_reject || eval_done!==!TIMEOUT || (eval_done && eval_good!==!LOW))
            $fatal(1,"unexpected score or early reject");
        echo(1);
        if (!eval_reject || accepted) $fatal(1,"P%0d reject lost, trial P%0d",LAST+1,eq[6:3]);
        @(negedge clk);
        launch(4'(LAST));
        if (writes!==24'h020603) $fatal(1,"PIPE Control3 %h",writes);
        wait(eval_done); repeat(2) @(negedge clk);
        if (LOW) begin
            launch(6);
            wait(eval_done); repeat(2) @(negedge clk);
        end
        if (!accepted || eq[6:3]!=(LOW ? 6 : LAST)) $fatal(1,"final trial P%0d",eq[6:3]);
        $display("PASS RP=%b Gen%0d mode=%0d P%0d NACK -> P%0d, PIPE 02 06 03, final P%0d",ROOT,G,MODE,LAST+1,LAST,eq[6:3]);
        $finish;
    end
    initial #212000 $fatal(1,"feedback timeout");
endmodule
