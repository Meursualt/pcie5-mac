module tb_margin;
    bit clk, rst_n, dl_active, retimer, rx_valid, clear_done;
    bit margin_idle=1;
    bit in_l0=1, in_recovery;
    bit [2:0] gen=5;
    bit [14:0] rx_cmd;
    bit [1:0] phy_status;
    bit [5:0] errors;
    bit [6:0] samples;
    bit [15:0] control=16'h9c38;
    wire [15:0] status;
    wire [14:0] tx_cmd;
    wire [11:0] phy_control;
    always #5 clk=!clk;
    pcie_margin #(.ROOT_PORT(1),.LANES(16),
        .GEN4_TIME_STEPS(8),.GEN4_TIME_RANGE(25),.GEN4_VOLT_STEPS(0),
        .GEN5_TIME_STEPS(63),.GEN5_TIME_RANGE(50),.GEN5_VOLT_RANGE(45)) dut(.*,.tick_us(1'b1));
    task automatic check(input logic [15:0] cmd, result);
        control=cmd;
        @(negedge clk);
        if (status!==result || tx_cmd!=={cmd[15:8],cmd[6:0]})
            $fatal(1,"margin %h got %h expected %h",cmd,status,result);
    endtask
    task automatic ack(input bit nak);
        margin_idle=!phy_control[0];
        phy_status=nak ? 2 : 1;
        @(negedge clk); phy_status=0;
    endtask
    initial begin
        repeat(2) @(negedge clk); rst_n=1; dl_active=1;
        check(16'h9c38,16'h9c38);
        check(16'h8809,16'h1709);
        check(16'h9009,16'h0f09);
        check(16'h8909,16'h2009);
        check(16'h8a09,16'h3f09);
        check(16'h8b09,16'h3209);
        check(16'h8c09,16'h2d09);
        // A limit belongs to future steps in this L0 interval. Preserve
        // a running measurement across same-speed Recovery, then apply
        // the default to the first new step after L1 or Recovery.
        for (int i=0;i<3;i++) begin
            bit live, held;
            live=i==1; held=i==2;
            if (live) check(16'hc711,16'hc711);
            else check(16'hc111,16'hc111);
            if (!held) check(16'h9c38,16'h9c38);
            if (live) begin
                check(16'h0219,16'h4019); ack(0);
                check(16'h9c38,16'h9c38);
            end
            in_l0=0; in_recovery=live || held;
            repeat(3) @(negedge clk);
            in_l0=1; in_recovery=0;
            if (live) begin
                errors=5; check(16'h0219,16'h8519);
                if (!phy_control[0]) $fatal(1,"running step lost limit");
                errors=0;
            end
            // A Set command still present in the register is valid
            // on return to L0. It supplies one instead of four.
            if (held) check(16'hc111,16'hc111);
            check(16'h9c38,16'h9c38);
            check(16'h0319,16'h4019); ack(0);
            errors=held ? 1 : 4; check(16'h0319,{2'b10,errors,8'h19});
            if (!phy_control[0]) $fatal(1,"stopped at limit case %0d",i);
            errors++; check(16'h0319,{2'b10,errors,8'h19});
            if (phy_control[0]) $fatal(1,"missed limit case %0d",i);
            ack(0);
            check(16'h0319,{2'b00,errors,8'h19}); errors=0;
            check(16'h9c38,16'h9c38);
            check(16'h0f11,16'h0f11);
            check(16'h9c38,16'h9c38);
        end
        check(16'hc311,16'hc311);
        check(16'h0519,16'h4019);
        if (phy_control!==12'h85f) $fatal(1,"right step");
        ack(0); errors=3; samples=31;
        check(16'h0519,16'h8319);
        check(16'h8f09,16'h1f09);
        if (phy_control!==12'h853) $fatal(1,"measurement lost");
        control=16'h5510;
        @(negedge clk);
        if (phy_control!==12'h857) $fatal(1,"clear and maintain");
        clear_done=1; errors=0; @(negedge clk); clear_done=0;
        check(16'h5510,16'h5511);
        check(16'h0519,16'h8019);
        check(16'h0619,16'h4019);
        if (phy_control!==12'h86f) $fatal(1,"change offset");
        ack(0); errors=4;
        repeat(2) @(negedge clk);
        if (status!==16'h8419 || phy_control!==0) $fatal(1,"premature final status");
        errors=5; ack(0); errors=0;
        check(16'h0619,16'h0519);
        check(16'h4519,16'h4019);
        if (phy_control!==12'h05f) $fatal(1,"left step");
        ack(0);
        check(16'h8421,16'h4021);
        if (phy_control!==0) $fatal(1,"direction changed without stop");
        ack(0); @(negedge clk);
        if (phy_control!==12'h84d) $fatal(1,"voltage down");
        ack(1); ack(0);
        check(16'h8421,16'hc021);
        check(16'h2121,16'h4021); check(16'h2121,16'hc021);
        check(16'h0f10,16'h0f11);
        retimer=1; rx_cmd={8'h1a,7'h0a};
        check(16'h880a,16'h0f11);
        rx_valid=1;
        check(16'h880a,16'h1a0a);
        // Control SKP immediately precedes SDS in Recovery.Idle.
        // Capture the reply even if the received Usage Model is set.
        in_l0=0; in_recovery=1;
        rx_cmd={8'h33,7'h4a};
        check(16'h880a,16'h334a);
        rx_valid=0; in_recovery=0; in_l0=1;
        check(16'h880a,16'h334a);
        retimer=0;
        check(16'h0219,16'h4019); ack(0);
        in_l0=0; in_recovery=1;
        @(negedge clk);
        if (!phy_control[0]) $fatal(1,"same rate recovery lost step");
        gen=4; @(negedge clk);
        if (phy_control || status) $fatal(1,"sample across speed change");
        ack(0); in_l0=1; in_recovery=0;
        check(16'h0219,0);
        check(16'h9c38,16'h9c38);
        check(16'h8809,16'h1409);
        check(16'h8909,16'h0009);
        check(16'h8a09,16'h0809);
        check(16'h8b09,16'h1909);
        check(16'h8c09,16'h0009);
        // A timing-only Gen4 PHY must not receive a voltage start,
        // even at zero offset. Timing accepts exactly the listed limit.
        check(16'h0021,16'h4021); check(16'h0021,16'hc021);
        if (phy_control) $fatal(1,"unsupported voltage");
        check(16'h0919,16'h4019); check(16'h0919,16'hc019);
        if (phy_control) $fatal(1,"excess time offset");
        check(16'h0819,16'h4019);
        if (phy_control!==12'h88f) $fatal(1,"Gen4 last step");
        ack(0);
        in_l0=0; @(negedge clk);
        if (phy_control || status) $fatal(1,"sampling in L1");
        ack(0); in_l0=1; gen=5;
        check(16'h9c38,16'h9c38);
        check(16'h8809,16'h1709);
        check(16'h0919,16'h4019);
        margin_idle=0;
        repeat(97997) @(negedge clk);
        if (status!==16'h4019) $fatal(1,"premature setup timeout");
        repeat(4) @(negedge clk);
        if (status!==16'hc019 || phy_control) $fatal(1,"100 ms setup deadline");
        ack(0);
        check(16'h0919,16'hc019);
        // A new setup can include time spent waiting for the old
        // offset to return to normal. Count from command receipt.
        check(16'h9c38,16'h9c38);
        check(16'h0419,16'h4019); ack(0);
        check(16'h9c38,16'h9c38);
        check(16'h0321,16'h4021);
        repeat(35000) @(negedge clk);
        if (phy_control || status!==16'h4021) $fatal(1,"Stop lost during setup");
        ack(0); @(negedge clk);
        if (phy_control!==12'h03d) $fatal(1,"deferred voltage step");
        margin_idle=0;
        in_l0=0; in_recovery=1;
        repeat(62996) @(negedge clk);
        if (status!==16'h4021) $fatal(1,"premature deferred timeout");
        repeat(3) @(negedge clk);
        if (status!==16'hc021 || phy_control) $fatal(1,"setup during Recovery %h",status);
        ack(0); in_l0=1; in_recovery=0;
        check(16'h0321,16'hc021);
        dl_active=0; @(negedge clk);
        if (status!==0 || phy_control!==0) $fatal(1,"DL_Down");
        $display("PASS margining: Gen4 timing only, Gen5 time and voltage, samples, limits across L1 and Recovery, clear, NAK and retimer");
        $finish;
    end
endmodule
