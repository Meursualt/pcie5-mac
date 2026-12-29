`timescale 1ps/1ps
// Base 5.0 4.2.13.2. Collapse each nominal microsecond to one
// edge, including a full extra tick to publish the registered result.
module tb_margin_budget;
    bit clk, rst_n, margin_idle=1;
    bit [1:0] phy_status;
    bit [15:0] control=16'h9c38;
    wire [15:0] status;
    wire [11:0] phy_control;
    time period_ps=1_020_300;
    always #(period_ps/2) clk=!clk;
    pcie_margin dut(.clk,.rst_n,.tick_us(1'b1),.dl_active(1'b1),.in_l0(1'b1),
        .in_recovery(1'b0),.retimer(1'b0),.gen(3'd5),.control,.status,.rx_valid(1'b0),
        .rx_cmd(15'd0),.phy_control,.phy_status,.clear_done(1'b0),.margin_idle,
        .samples(7'd0),.errors(6'd0));

    initial begin
        time start;
        repeat(2) @(negedge clk); rst_n=1;
        @(negedge clk); control=16'h011e;
        @(posedge clk); start=$time;
        @(negedge clk); margin_idle=0;
        if (status!==16'h401e || phy_control!==12'h81f) $fatal(1,"timing step");
        // The PHY never replies. Check the external deadline in wall time.
        #(100ms-($time-start));
        if (status!==16'hc01e || phy_control!==0)
            $fatal(1,"100 ms at +20300 ppm: status=%h control=%h",status,phy_control);
        @(negedge clk); phy_status=1;
        @(negedge clk); phy_status=0; margin_idle=1;
        @(negedge clk);
        if (status!==16'hc01e || phy_control!==0) $fatal(1,"late response revived setup");

        // On the fast clock, a reply one tick before expiry still starts sampling.
        control=16'h9c38; period_ps=984_700;
        @(negedge clk);
        if (status!==16'h9c38) $fatal(1,"No Command");
        control=16'h021e;
        @(negedge clk); margin_idle=0;
        repeat(97998) @(negedge clk);
        if (status!==16'h401e || phy_control!==12'h823) $fatal(1,"premature timeout");
        phy_status=1; @(negedge clk); phy_status=0;
        repeat(3) @(negedge clk);
        if (status!==16'h801e || phy_control!==12'h823) $fatal(1,"missed PHY reply");
        $display("PASS Gen5 EP: setup bounded at +20300 ppm, late reply ignored, final timely reply at -15300 ppm");
        $finish;
    end
endmodule
