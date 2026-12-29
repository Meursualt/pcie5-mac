// A local Sample Count query can reach the MAC before the PHY has
// reset the counters for the next offset (PIPE 5.1 Table 8-5).
module tb_margin_step;
    bit clk, rst_n;
    bit [15:0] control=16'h9c38;
    bit [7:0] p2m;
    wire [7:0] m2p;
    wire [15:0] status;
    wire [11:0] phy_control;
    wire [1:0] phy_status;
    wire [6:0] samples;
    wire [5:0] errors;
    wire clear_done, margin_idle;
    always #5 clk=!clk;
    pcie_margin #(.ROOT_PORT(1)) lane(
        .clk,.rst_n,.tick_us(1'b0),.dl_active(rst_n),.in_l0(1'b1),.in_recovery(1'b0),
        .retimer(1'b0),.gen(3'd5),.control,.status,.rx_valid(1'b0),.rx_cmd(15'd0),
        .phy_control,.phy_status,.samples,.errors,.clear_done,.margin_idle);
    pcie_pipe_bus bus(.clk,.rst_n,.phy_status(1'b0),.gen(3'd5),.pclk_rate(5'd4),
        .tx_eq_phase(1'b0),
        .rate_ready(1'b1),.p2m,.m2p,.polarity(1'b0),.align_blocks(1'b0),.eval_req(1'b0),
        .eval_reject(1'b0),.eval_phase(1'b0),.deemph(18'd1),.peer_limits(12'd0),.tx_margin(3'd0),
        .margin_control(phy_control),.margin_status(phy_status),.samples,.errors,
        .clear_done,.margin_idle,.elastic_reset(1'b0));

    task automatic command(input logic [15:0] cmd, reply);
        control=16'h9c38; @(negedge clk);
        if (status!==16'h9c38) $fatal(1,"No Command");
        control=cmd; @(negedge clk);
        if (status!==reply) $fatal(1,"command %h got %h expected %h",cmd,status,reply);
    endtask
    task automatic drive(input logic [7:0] b);
        p2m=b; @(negedge clk); p2m=0;
    endtask
    task automatic report(input logic [7:0] count, input bit start);
        drive(8'h10); drive(1); drive(count);
        drive(start ? 8'h10 : 8'h20); drive(2); drive(0);
        if (start) begin drive(8'h20); drive(0); drive(1); end
        if (m2p!==8'h50) $fatal(1,"missing report Ack");
        @(negedge clk);
    endtask
    task automatic request(input logic [47:0] expected);
        while (!m2p) @(negedge clk);
        for (int i=5;i>=0;i--) begin
            if (m2p!==expected[8*i+:8]) $fatal(1,"unexpected PIPE byte %h",m2p);
            @(negedge clk);
        end
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        command(16'h0219,16'h4019);
        request(48'h100182_20000f); drive(8'h50); report(0,1);
        report(37,0);
        command(16'h8f09,16'h2509);
        command(16'h0319,16'h4019);
        request(48'h10000f_200183);
        command(16'h8f09,16'h0009);
        drive(8'h50);
        repeat(5) @(negedge clk);
        if (status!==16'h0009 || samples!==37) $fatal(1,"stale count after Ack");
        report(0,1);
        report(11,0);
        command(16'h8f09,16'h0b09);
        command(16'h0319,16'h8019);
        command(16'h8f09,16'h0b09);
        $display("PASS margin sample count: delayed offset Ack, reset report, repeated step");
        $finish;
    end
    initial #2000 $fatal(1,"margin step timeout");
endmodule
