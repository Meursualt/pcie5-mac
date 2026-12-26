module tb_flow;
    import pcie_dl_pkg::*;
    bit clk, rst_n, link_up, in_l0, grant, feature_enable=1;
    bit [2:0] consume, released, dllp_valid;
    bit [95:0] dllp;
    bit [26:0] costs, returned;
    wire [2:0] credit_ok;
    wire valid, dl_up, dl_active, scaled, feature_valid, fc_error, have_fc;
    wire [22:0] remote_features;
    wire [31:0] packet;
    always #5 clk=!clk;
    pcie_flow #(.ND(3)) dut(.*, .received_tlp(1'b0),.mps(3'd0),
        .extended_sync(1'b0),.pclk_rate(5'd0));
    task automatic advance(input logic [7:0] kind);
        if (!valid || packet[7:0]!==kind) $fatal(1,"expected %h, received %h",kind,packet);
        grant=1;
        @(negedge clk);
        grant=0;
    endtask
    task automatic update(input logic [31:0] p);
        dllp_valid=1;
        dllp=p;
        @(negedge clk);
        dllp_valid=0;
        #1;
    endtask
    initial begin
        repeat(2) @(negedge clk);
        rst_n=1; link_up=1; in_l0=1;
        @(negedge clk);
        if (packet!==32'h01000002) $fatal(1,"feature vector");
        update(32'h01000002);
        if (packet!==32'h01008002 || !scaled) $fatal(1,"feature ACK");
        update(32'h01008002);
        if (packet!==32'h40104240) $fatal(1,"PH and PD scale 1");
        // HdrScale=10, DataScale=11 gives 4 headers and 16 payload units.
        // NP uses 16 headers and 4 data credits. Cpl advertises infinity.
        dllp={32'h00104060,32'h0160c050,32'h01708040}; dllp_valid=7;
        advance(8'h40); dllp_valid=0;
        advance(8'h50); advance(8'h60);
        if (!dl_up || dl_active || |credit_ok) $fatal(1,"FC_INIT2 status");
        dllp[31:0]=32'h017080c0; dllp_valid=1;
        advance(8'hc0); dllp_valid=0;
        advance(8'hd0); advance(8'he0);
        costs={9'd256,9'd1,9'd4};
        #1;
        if (!dl_active || credit_ok!==7) $fatal(1,"initial limits %b",credit_ok);
        consume=7;
        repeat (4) @(negedge clk);
        consume=0;
        if (credit_ok!==3'b100) $fatal(1,"scaled exhaustion %b",credit_ok);
        // A change of scale is invalid even before a good UpdateFC in
        // the same beat. Ignore the stale InitFC2 following both updates.
        dllp_valid=7; dllp={32'h017080c0,32'h02b08080,32'h02a08080};
        #1;
        if (!fc_error) $fatal(1,"earlier scale fault lost");
        @(negedge clk);
        dllp_valid=0; #1;
        if (!credit_ok[0] || fc_error) $fatal(1,"scaled update lost behind late InitFC2");
        dllp_valid=1; dllp[31:0]=32'h02a08080;
        #1;
        if (!fc_error) $fatal(1,"changed scale not caught");
        @(negedge clk);
        dllp_valid=0;
        costs[17:9]=0;
        #1;
        if (!credit_ok[1]) $fatal(1,"header-only NP");
        consume=2;
        repeat(12) @(negedge clk);
        consume=0;
        if (credit_ok[1]) $fatal(1,"NP exhausted all 16 headers");
        released=1; returned=9'd4;
        @(negedge clk);
        released=0;
        if (packet!==32'h44504280) $fatal(1,"returned P credits %h",packet);
        advance(8'h80);
        repeat(1900) @(negedge clk);
        advance(8'h90); advance(8'h80);
        if (valid) $fatal(1,"infinite completion update");
        link_up=0;
        @(negedge clk);
        link_up=1; feature_enable=0;
        @(negedge clk);
        dllp={32'h00000060,32'h01010050,32'h01708040}; dllp_valid=7;
        advance(8'h40); dllp_valid=0;
        advance(8'h50); advance(8'h60);
        dllp[31:0]=32'h010000c0; dllp_valid=1;
        advance(8'hc0); dllp_valid=0;
        advance(8'hd0); advance(8'he0);
        costs[8:0]=1; consume=1;
        @(negedge clk);
        consume=0;
        if (scaled || credit_ok[0]) $fatal(1,"unnegotiated scale bits increased credits");
        $display("PASS VC0 flow: discovery, scale 1/4/16, six pools, infinite Cpl, timed updates");
        $finish;
    end
endmodule
