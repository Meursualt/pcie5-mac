// PIPE table 8-5. A delayed write, a posted Start result and an
// unsolicited sample update each have different completion semantics.
module tb_margin_bus;
    bit clk, rst_n, in_l0=1;
    bit [2:0] gen=5, tx_margin;
    bit [7:0] p2m;
    bit [15:0] control=16'h9c38;
    wire [7:0] m2p;
    wire [15:0] status;
    wire [11:0] phy_control;
    wire [1:0] phy_status;
    wire [6:0] samples;
    wire [5:0] errors;
    wire clear_done, margin_idle;
    always #5 clk=!clk;
    pcie_margin #(.ROOT_PORT(1),.GEN4_TIME_STEPS(63),.GEN4_VOLT_STEPS(127)) lane(
        .clk,.rst_n,.tick_us(1'b0),.dl_active(rst_n),
        .in_l0,.in_recovery(1'b0),.retimer(1'b0),.gen,.control,.status,
        .rx_valid(1'b0),.rx_cmd(15'd0),.phy_control,.phy_status,.samples,.errors,.clear_done,.margin_idle);
    pcie_pipe_bus bus(.clk,.rst_n,.phy_status(1'b0),.gen,.pclk_rate(5'd4),.rate_ready(1'b1),
        .tx_eq_phase(1'b0),
        .p2m,.m2p,.polarity(1'b0),
        .align_blocks(1'b0),.eval_req(1'b0),.eval_reject(1'b0),.eval_phase(1'b0),.deemph(18'd1),
        .peer_limits(12'd0),.tx_margin,.margin_control(phy_control),.margin_status(phy_status),
        .samples,.errors,.clear_done,.margin_idle,.elastic_reset(1'b0));

    task automatic drive(input logic [7:0] b);
        p2m=b; @(negedge clk); p2m=0;
    endtask
    task automatic outgoing(input logic [23:0] expected);
        logic [23:0] word;
        while (!m2p) @(negedge clk);
        for (int i=0;i<3;i++) begin word={word[15:0],m2p}; @(negedge clk); end
        if (word!==expected) $fatal(1,"MAC wrote %h expected %h",word,expected);
    endtask
    task automatic report(input logic [7:0] addr, value);
        drive(8'h20); drive(addr); drive(value);
        if (m2p!==8'h50) $fatal(1,"missing Write Ack");
        @(negedge clk);
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1; tx_margin=2;
        outgoing(24'h240802);
        // Hold the TxMargin Ack until a queued Start has been cancelled.
        control=16'h0419; repeat(3) @(negedge clk);
        if (!phy_control[0] || !margin_idle) $fatal(1,"start was not queued");
        gen=4; repeat(3) @(negedge clk); control=16'h9c38;
        drive(8'h50); repeat(4) begin
            if (m2p || !margin_idle) $fatal(1,"cancelled step leaked onto PIPE");
            @(negedge clk);
        end
        // Start has reached the PHY, but L0 is lost before its status.
        control=16'h7f19; // 63 steps left
        outgoing(24'h10013f); outgoing(24'h20000f); drive(8'h50);
        in_l0=0; repeat(2) @(negedge clk);
        control=16'hff21; in_l0=1;
        report(0,1);
        if (margin_idle || status==16'h8021) $fatal(1,"late Start accepted as Stop");
        outgoing(24'h100100); outgoing(24'h200000); drive(8'h50);
        repeat(4) @(negedge clk);
        if (phy_control || margin_idle) $fatal(1,"step changed before Stop completed");
        report(0,1);
        outgoing(24'h1001ff); outgoing(24'h20000d); drive(8'h50); report(0,1);
        report(2,3); repeat(2) @(negedge clk);
        if (status!==16'h8321) $fatal(1,"new step status %h",status);

        // A periodic update (even zero) before the Write Ack is stale.
        control=16'h5510;
        outgoing(24'h200005);
        report(2,0); report(2,4);
        if (status==16'h5511 || clear_done) $fatal(1,"unsolicited update completed Clear");
        drive(8'h50); report(2,2);
        if (status==16'h5511 || clear_done) $fatal(1,"nonzero Clear response");
        report(2,0); repeat(2) @(negedge clk);
        if (status!==16'h5511 || !phy_control[0]) $fatal(1,"lost clear or offset");
        control=16'hff21; repeat(3) @(negedge clk);
        if (status!==16'h8021 || m2p) $fatal(1,"clear disturbed measurement");
        control=16'h0f10;
        outgoing(24'h100100); outgoing(24'h200000); drive(8'h50); report(0,1);
        repeat(2) @(negedge clk);
        if (!margin_idle || status!==16'h0f11) $fatal(1,"normal settings");
        // Re-enter L0 with the data link still active. The previous
        // limit of seven expires, so the fifth error must issue Stop.
        control=16'hc711; @(negedge clk);
        if (status!==control) $fatal(1,"limit command");
        control=16'h9c38; @(negedge clk);
        in_l0=0; repeat(3) @(negedge clk); in_l0=1;
        // PIPE 5.1 Table 8-5. The count can continue advancing while
        // the PHY moves back to the default sampling position.
        control=16'h3f19; // 63 steps right
        outgoing(24'h1001bf); outgoing(24'h20000f); drive(8'h50); report(0,1);
        report(2,4); repeat(2) @(negedge clk);
        if (status!==16'h8419 || !phy_control[0]) $fatal(1,"limit must be exceeded");
        report(2,5);
        outgoing(24'h100100); outgoing(24'h200000); drive(8'h50);
        if (status!==16'h8519 || margin_idle) $fatal(1,"premature final status %h",status);
        drive(8'h10); drive(1); drive(127);
        drive(8'h10); drive(2); drive(63);
        if (status!==16'h8519 || samples || errors!=5) $fatal(1,"uncommitted final counts");
        report(0,1); repeat(2) @(negedge clk);
        if (status!==16'h3f19 || samples!=127 || !margin_idle) $fatal(1,"final counts %h",status);
        control=16'h9c38; @(negedge clk);
        control=16'h8f09; @(negedge clk);
        if (status!==16'h7f09) $fatal(1,"saturated sample count %h",status);
        $display("PASS integrated margin: time +/-63, voltage -127, cancelled launch, late Start vs Stop, ordered clear, L0 limit, final counts");
        $finish;
    end
    initial #4000 $fatal(1,"timeout control=%h status=%h PHY=%h",control,status,phy_control);
endmodule
