// Link feature bit 0 is set, but the peer initializes VC0 with zero scales.
// Check inbound UpdateFC independently of the scale used on outgoing DLLPs.
module tb_fc_scales;
    bit clk, rst_n, link_up;
    bit [7:0] dllp_valid;
    bit [255:0] dllp;
    bit [2:0] consume, released;
    wire [2:0] credit_ok;
    wire dl_active, dl_up, scaled, fc_error, valid;
    wire [31:0] packet;
    always #5 clk=!clk;
    pcie_flow #(.ND(8)) dut(
        .clk,.rst_n,.link_up,.in_l0(link_up),.tx_enabled(link_up),.link_disable(1'b0),
        .feature_enable(1'b1),.extended_sync(1'b0),.pclk_rate(5'd4),.mps(3'd0),
        .old_post(1'b0),.posted_full(1'b0),.received_tlp(1'b0),.dllp_valid,.dllp,
        .costs({9'd8,9'd1,9'd8}),.returned(27'd8),.consume,.released,.grant(valid),
        .valid,.packet,.dl_up,.dl_active,.scaled,.credit_ok,.fc_error);

    initial begin
        repeat (2) @(negedge clk);
        rst_n=1;
        link_up=1;
        @(negedge clk);
        dllp_valid=1;
        dllp=32'h01000002;
        @(negedge clk);
        if (packet!==32'h01008002) $fatal(1,"feature ACK");
        // Wire order: Feature ACK, one P, one NP and unlimited Cpl.
        dllp_valid=8'h0f;
        dllp={32'h00000060,32'h01400050,32'h08400040,32'h01008002};
        @(negedge clk);
        dllp_valid=0;
        repeat (3) @(negedge clk);
        if (!dl_up || dl_active || !scaled) $fatal(1,"InitFC2");
        repeat (2) @(negedge clk);
        // The same changed HdrScale in the final InitFC2 cycle and in Active.
        dllp_valid=8'h80;
        dllp[255:224]=32'h10804080;
        #1;
        if (!fc_error) $fatal(1,"missed HdrScale change during InitFC2");
        @(negedge clk);
        dllp_valid=0;
        if (!dl_active || scaled || credit_ok!==7) $fatal(1,"VC0 fallback");
        consume=1;
        @(negedge clk);
        consume=2;
        @(negedge clk);
        consume=0;
        if (credit_ok!==4) $fatal(1,"initial limits");
        // A correct NP update precedes a changed DataScale for NP and
        // a changed HdrScale for P. Only the first update grants credit.
        dllp_valid=8'h91;
        dllp[31:0]=32'h02800090;
        dllp[159:128]=32'h03d00090;
        @(negedge clk);
        if (credit_ok!==6 || !fc_error) $fatal(1,"bad update accepted: credit_ok=%b fc_error=%b",credit_ok,fc_error);
        dllp_valid=8'h01;
        dllp[31:0]=32'h10800080;
        consume=2;
        released=1;
        @(negedge clk);
        if (credit_ok!==5 || fc_error || !valid || packet!==32'h48400280)
            $fatal(1,"corrected P, exhausted NP or outgoing zero scales");
        $display("PASS zero-scale VC0: InitFC2, Active, mixed UpdateFC and refill");
        $finish;
    end
endmodule
