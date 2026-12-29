// A Retimer may return broadcast results before the local PHY has
// committed its final Stop counts. Base 5.0 sections 4.2.13.2-3.
module tb_margin_broadcast #(parameter int NEXT=0);
    bit clk, rst_n, rx_valid, recovery;
    bit [15:0] control=16'h9c38;
    bit [14:0] rx_cmd;
    bit [7:0] p2m;
    wire [7:0] m2p;
    wire [15:0] status;
    wire [14:0] tx_cmd;
    wire [11:0] phy_control;
    wire [1:0] phy_status;
    wire [6:0] samples;
    wire [5:0] errors;
    wire clear_done, margin_idle;
    always #1 clk=!clk;
    pcie_margin #(.ROOT_PORT(1)) lane(
        .clk,.rst_n,.tick_us(1'b0),.dl_active(rst_n),.in_l0(!recovery),.in_recovery(recovery),
        .retimer(1'b1),.gen(3'd5),.control,.status,.rx_valid,.rx_cmd,.tx_cmd,
        .phy_control,.phy_status,.samples,.errors,.clear_done,.margin_idle);
    pcie_pipe_bus bus(.clk,.rst_n,.phy_status(1'b0),.gen(3'd5),.pclk_rate(5'd4),
        .tx_eq_phase(1'b0),
        .rate_ready(1'b1),.p2m,.m2p,.polarity(1'b0),.align_blocks(1'b0),.eval_req(1'b0),
        .eval_reject(1'b0),.eval_phase(1'b0),.deemph(18'd1),.peer_limits(12'd0),.tx_margin(3'd0),
        .margin_control(phy_control),.margin_status(phy_status),.samples,.errors,
        .clear_done,.margin_idle,.elastic_reset(1'b0));

    task automatic drive(input logic [7:0] b);
        p2m=b; @(negedge clk); p2m=0;
    endtask
    task automatic report(input logic [7:0] count, err, input bit completion);
        drive(8'h10); drive(1); drive(count);
        drive(completion ? 8'h10 : 8'h20); drive(2); drive(err);
        if (completion) begin drive(8'h20); drive(0); drive(1); end
        if (m2p!==8'h50) $fatal(1,"missing PHY report Ack");
        @(negedge clk);
    endtask
    task automatic request(input logic [23:0] expected);
        while (!m2p) @(negedge clk);
        for (int i=2;i>=0;i--) begin
            if (m2p!==expected[8*i+:8]) $fatal(1,"unexpected PIPE byte %h",m2p);
            @(negedge clk);
        end
    endtask
    // One Retimer (Rx B). Read the response after 10 us at 1 GHz.
    task automatic broadcast_cmd(input logic [15:0] cmd, reply);
        control=cmd;
        repeat(10000) @(negedge clk);
        if (tx_cmd!=={cmd[15:8],cmd[6:0]}) $fatal(1,"downstream command");
        rx_valid=1; rx_cmd={reply[15:8],reply[6:0]};
        @(negedge clk); rx_valid=0;
        if (status!==reply) $fatal(1,"broadcast %h returned %h",cmd,status);
    endtask
    task automatic measure;
        control=16'h0219;
        request(24'h100182); request(24'h20000f); drive(8'h50); report(0,0,1);
        repeat(10000) @(negedge clk);
        report(84,2,0); @(negedge clk);
        if (status!==16'h8219) $fatal(1,"local measurement");
        broadcast_cmd(16'h9c38,16'h9c38);
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        broadcast_cmd(16'h9c38,16'h9c38);
        measure();
        fork
            broadcast_cmd(16'h0f10,16'h0f12);
            begin
                request(24'h100100); request(24'h200000); drive(8'h50);
            end
        join
        broadcast_cmd(16'h9c38,16'h9c38);
        broadcast_cmd(16'h5510,16'h5512);
        broadcast_cmd(16'h9c38,16'h9c38);
        // A valid step may be cancelled in setup. An out-of-range step
        // is rejected locally. Neither reaches the PHY to reset errors.
        if (NEXT==1 || NEXT==2) begin
            control=NEXT==1 ? 16'h4219 : 16'h2119;
            repeat(10000) @(negedge clk);
            if (status!==(NEXT==1 ? 16'h4019 : 16'hc019)) $fatal(1,"step status %h",status);
            broadcast_cmd(16'h9c38,16'h9c38);
            if (NEXT==1) begin
                broadcast_cmd(16'h0f10,16'h0f12);
                broadcast_cmd(16'h9c38,16'h9c38);
            end
        end else if (NEXT==4) begin
            // Keep the next valid step pending. It must start only
            // after the older Clear has completed on PIPE.
            control=16'h0219; repeat(10000) @(negedge clk);
            if (status!==16'h4019) $fatal(1,"deferred step status %h",status);
        end
        recovery=NEXT==3;
        report(86,3,1);
        if (recovery) begin
            repeat(10000) begin
                @(negedge clk);
                if (m2p) $fatal(1,"Clear issued in Recovery");
            end
            recovery=0;
        end
        request(24'h200004); drive(8'h50); report(86,0,0);
        if (NEXT!=4) repeat(12) begin
            @(negedge clk);
            if (m2p || !margin_idle || errors || samples!=86 || status!==16'h9c38)
                $fatal(1,"clear disturbed final counts or broadcast response");
        end

        // A completed Clear still in the register must not clear errors
        // gathered later when a threshold crossing forces a new Stop.
        measure();
        fork
            broadcast_cmd(16'h5510,16'h5512);
            begin
                request(24'h200007); drive(8'h50); report(85,0,0);
                report(86,5,0);
                request(24'h100100); request(24'h200000); drive(8'h50); report(87,6,1);
                repeat(12) begin
                    @(negedge clk);
                    if (m2p || errors!=6) $fatal(1,"broadcast Clear executed twice");
                end
            end
        join
        broadcast_cmd(16'h9c38,16'h9c38);
        control=16'h0219; repeat(10000) @(negedge clk);
        if (status!==16'h0619) $fatal(1,"lost errors after Clear");
        $display("PASS broadcast Clear survives delayed local Stop and executes once, NEXT=%0d",NEXT);
        $finish;
    end
    initial #2200000 $fatal(1,"missing local PIPE request, control=%h errors=%d",control,errors);
endmodule
