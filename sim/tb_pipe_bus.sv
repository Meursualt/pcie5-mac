module tb_pipe_bus;
    bit clk, rst_n, polarity, align_blocks, eval_req, eval_reject, eval_phase, elastic_reset;
    bit [7:0] p2m;
    bit [17:0] deemph=1;
    bit [11:0] peer_limits, margin_control;
    bit [2:0] tx_margin;
    wire [7:0] m2p;
    wire [1:0] margin_status;
    wire [6:0] samples;
    wire [5:0] errors;
    bit phy_status=1;
    wire eval_done, eval_good, clear_done, margin_idle;
    always #5 clk=!clk;
    pcie_pipe_bus #(.MIN_FOM(80)) dut(.*,
        .tx_eq_phase(1'b0),
        .gen(3'd1),.pclk_rate(5'd0),.rate_ready(1'b1),
        .presets_ready(),.preset_taps(),.local_limits());

    task automatic cycle(input logic [7:0] phy, mac);
        p2m=phy;
        #1;
        if (m2p!==mac) $fatal(1,"expected %h, received %h at %0t",mac,m2p,$time);
        @(negedge clk);
    endtask
    task automatic phy_write(input logic [11:0] addr, input logic [7:0] value, input logic commit);
        cycle({commit ? 4'h2 : 4'h1,addr[11:8]},0);
        cycle(addr[7:0],0);
        cycle(value,0);
    endtask
    task automatic phy_read(input logic [11:0] addr, input logic [7:0] expected);
        cycle({4'h3,addr[11:8]},0); cycle(addr[7:0],0);
        cycle(0,8'h40); cycle(0,expected);
    endtask
    initial begin
        repeat (3) @(negedge clk);
        rst_n=1;
        deemph={6'd8,6'd28,6'd4};
        repeat (3) cycle(0,0);
        phy_status=0;
        cycle(0,0);
        cycle(0,0);
        // Full duplex: the PHY writes a margin report while TX is busy.
        cycle(8'h10,8'h14); cycle(1,2); cycle(23,4);
        if (samples!==0) $fatal(1,"premature commit");
        cycle(8'h10,8'h14); cycle(2,3); cycle(5,28);
        if (samples!==0 || errors!==0) $fatal(1,"partial margin report");
        cycle(8'h20,8'h24); cycle(0,4); cycle(1,8);
        if (samples!==23 || errors!==5 || margin_status!==1) $fatal(1,"atomic commit");
        align_blocks=1;
        cycle(0,8'h50);
        if (margin_status!==0) $fatal(1,"persistent strobe");
        // Responses remain legal while waiting for a write acknowledgment.
        cycle(8'h30,0); cycle(1,0);
        cycle(0,8'h40); cycle(0,23);
        cycle(8'h50,0);
        cycle(0,0);
        cycle(0,8'h20); cycle(0,8); cycle(0,1);
        cycle(8'h50,0);
        eval_req=1; eval_phase=1;
        cycle(0,0); cycle(0,8'h20); cycle(0,6); cycle(0,3);
        cycle(8'h50,0);
        phy_write(8'ha,86,1);
        if (!eval_done || !eval_good) $fatal(1,"evaluation result");
        eval_req=0;
        cycle(0,8'h50);
        if (eval_done) $fatal(1,"repeated evaluation");
        cycle(0,0); cycle(0,8'h20); cycle(0,6); cycle(0,2);
        cycle(8'h50,0);
        eval_phase=0;
        cycle(0,0); cycle(0,8'h20); cycle(0,6); cycle(0,0);
        cycle(8'h50,0);
        // Five writes take effect on a single commit, including a repeated address.
        phy_write(1,24,0); phy_write(2,6,0); phy_write(1,25,0); phy_write(3,1,0);
        if (samples!=23 || errors!=5) $fatal(1,"shadow state visible");
        phy_write(0,2,1);
        if (samples!=25 || errors!=6 || margin_status!=2)
            $fatal(1,"delayed status group");
        cycle(0,8'h50);
        phy_read(0,0);
        // One TX status group replaces both sets of limits. Read
        // through RX status, then update Gen4 in the other direction.
        phy_write(12'h403,36,0); phy_write(12'h404,12,0);
        phy_write(12'h405,44,0); phy_write(12'h406,14,1); cycle(0,8'h50);
        phy_read(6,36); phy_read(7,12); phy_read(8,44); phy_read(9,14);
        phy_write(8,42,0); phy_write(9,11,1); cycle(0,8'h50);
        phy_read(12'h405,42); phy_read(12'h406,11);
        phy_read(12'h403,36); phy_read(12'h404,12);
        phy_read(5,0); phy_read(12'h407,0);
        elastic_reset=1;
        cycle(0,0); elastic_reset=0;
        cycle(0,0); cycle(0,8'h20); cycle(0,8); cycle(0,3);
        cycle(8'h50,0);
        // Coincident reset and alignment change share a single commit.
        align_blocks=0; elastic_reset=1;
        cycle(0,0); elastic_reset=0;
        cycle(0,8'h20); cycle(0,8); cycle(0,2);
        // Delay the acknowledgement and request a new reset while busy.
        elastic_reset=1;
        cycle(0,0); elastic_reset=0;
        repeat (4) cycle(0,0);
        cycle(8'h50,0);
        cycle(0,0); cycle(0,8'h20); cycle(0,8); cycle(0,2);
        cycle(8'h50,0);
        repeat (4) cycle(0,0);
        margin_control=12'h051;
        cycle(0,0); cycle(0,8'h10); cycle(0,1); cycle(0,5);
        cycle(0,8'h20); cycle(0,0); cycle(0,1); cycle(8'h50,0);
        eval_phase=1; eval_req=1;
        repeat (6) cycle(0,0);
        phy_write(0,1,1);
        cycle(0,8'h50); cycle(0,0); cycle(0,8'h20); cycle(0,6); cycle(0,3);
        cycle(8'h50,0);
        phy_write(8'ha,34,1);
        if (!eval_done || eval_good) $fatal(1,"second FOM");
        cycle(0,8'h50);
        eval_req=0;
        cycle(0,0); cycle(0,8'h20); cycle(0,6); cycle(0,2); cycle(8'h50,0);
        // Withdraw the first candidate while the PHY still owes an
        // acknowledgement. Its delayed high score belongs to neither retry.
        eval_req=1;
        cycle(0,0); cycle(0,8'h20); cycle(0,6); cycle(0,3);
        eval_req=0; cycle(0,0);
        eval_req=1; cycle(0,0);
        phy_write(8'ha,200,1);
        if (eval_done) $fatal(1,"cancel before ACK");
        cycle(0,8'h50); cycle(8'h50,0);
        cycle(0,0); cycle(0,8'h20); cycle(0,6); cycle(0,2); cycle(8'h50,0);
        cycle(0,0); cycle(0,8'h20); cycle(0,6); cycle(0,3); cycle(8'h50,0);
        // This time issue the deassertion before the stale result arrives.
        eval_req=0;
        cycle(0,0); cycle(0,8'h20); cycle(0,6); cycle(0,2); cycle(8'h50,0);
        eval_req=1;
        repeat(3) cycle(0,0);
        phy_write(8'ha,180,1);
        if (eval_done) $fatal(1,"cancel after ACK");
        cycle(0,8'h50);
        cycle(0,0); cycle(0,8'h20); cycle(0,6); cycle(0,3); cycle(8'h50,0);
        phy_write(8'ha,15,1);
        if (!eval_done || eval_good) $fatal(1,"new candidate score lost");
        // A NACK must survive the falling edge and a delayed Write Ack.
        eval_reject=1; eval_req=0;
        cycle(0,8'h50); eval_reject=0;
        cycle(0,0); cycle(0,8'h20); cycle(0,6); cycle(0,2);
        eval_req=1; repeat(3) cycle(0,0);
        cycle(8'h50,0);
        cycle(0,0); cycle(0,8'h20); cycle(0,6); cycle(0,6);
        repeat(5) cycle(0,0);
        cycle(8'h50,0);
        cycle(0,0); cycle(0,8'h20); cycle(0,6); cycle(0,3); cycle(8'h50,0);
        phy_write(8'ha,120,1);
        if (!eval_done || !eval_good) $fatal(1,"missing reevaluation after InvalidRequest");
        $display("PASS PIPE bus: atomic TX, simultaneous RX, ACK stalls, reads, FOM abort and restart");
        $finish;
    end
endmodule
