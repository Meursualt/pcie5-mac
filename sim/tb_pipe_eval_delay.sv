// PIPE 5.1 section 7.1.7. A queued evaluation can expire before the
// bus is available. Only an actual evaluation starts RxEqInProgress.
module tb_pipe_eval_delay;
    bit clk, rst_n, eval_req, eval_phase;
    bit [2:0] tx_margin;
    bit [7:0] p2m;
    wire [7:0] m2p;
    wire eval_done, eval_good;
    always #5 clk=!clk;
    pcie_pipe_bus bus(.clk,.rst_n,.phy_status(1'b0),.gen(3'd5),.pclk_rate(5'd4),
        .tx_eq_phase(1'b0),
        .rate_ready(1'b1),.p2m,.m2p,.polarity(1'b0),.align_blocks(1'b0),.eval_req,
        .eval_reject(1'b0),.eval_phase,.eval_done,.eval_good,.deemph(18'd1),
        .peer_limits(12'd0),.tx_margin,.margin_control(12'd0),.elastic_reset(1'b0));

    task automatic cycle(input logic [7:0] phy=0, mac=0);
        p2m=phy;
        if (m2p!==mac) $fatal(1,"phase %b request %b got %h expected %h",eval_phase,eval_req,m2p,mac);
        @(negedge clk);
    endtask
    task automatic hold_bus(input logic [2:0] margin);
        tx_margin=margin;
        cycle(); cycle(0,8'h24); cycle(0,8); cycle(0,margin);
        eval_phase=1; eval_req=1;
        repeat(4) cycle();
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1; cycle();
        hold_bus(1);
        eval_req=0;
        cycle(8'h50);
        repeat(6) cycle();
        // The equalizer registers eval_req and can drop it one PCLK
        // after the LTSSM has left the evaluation phase.
        hold_bus(2);
        cycle(8'h50);
        eval_phase=0; cycle();
        eval_req=0;
        repeat(6) cycle();
        // A request that survives the stall starts both bits together.
        hold_bus(3);
        cycle(8'h50); cycle();
        cycle(0,8'h20); cycle(0,6); cycle(0,3); cycle(8'h50);
        cycle(8'h20); cycle(10); cycle(55);
        if (!eval_done || !eval_good) $fatal(1,"lost evaluation");
        eval_req=0; cycle(0,8'h50);
        cycle(); cycle(0,8'h20); cycle(0,6); cycle(0,2);
        // A slow Ack can span the entire gap between two phases.
        // The PHY still needs a falling edge before the next start.
        eval_phase=0; repeat(4) cycle();
        eval_phase=1; eval_req=1; cycle(8'h50);
        cycle(); cycle(0,8'h20); cycle(0,6); cycle(0,0); cycle(8'h50);
        cycle(); cycle(0,8'h20); cycle(0,6); cycle(0,3); cycle(8'h50);
        eval_phase=0; eval_req=0;
        cycle(); cycle(0,8'h20); cycle(0,6); cycle(0,0); cycle(8'h50);
        cycle(8'h20); cycle(10); cycle(55);
        if (eval_done) $fatal(1,"stale result after phase exit");
        cycle(0,8'h50);
        $display("PASS PIPE evaluation: cancelled before dispatch, phase exit, accepted request");
        $finish;
    end
endmodule
