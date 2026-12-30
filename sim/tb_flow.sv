module tb_flow;
    import pcie_dl_pkg::*;
    bit clk, rst_n, link_up, link_disable, in_l0, grant, feature_enable=1, extended_sync;
    bit [4:0] pclk_rate;
    bit [2:0] consume, released, dllp_valid;
    bit [95:0] dllp;
    bit [26:0] costs, returned;
    wire [2:0] credit_ok;
    wire valid, dl_up, dl_active, scaled, feature_valid, fc_error, fc_timeout, have_fc;
    wire [22:0] remote_features;
    wire [31:0] packet;
    always #5 clk=!clk;
    pcie_flow #(.ND(3)) dut(.*,.both_due(),.dllp_enabled(),.tx_enabled(in_l0),.received_tlp(1'b0),.mps(3'd0),
        .old_post(1'b0),.posted_full(1'b0),.extended_sync,.pclk_rate);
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
    task automatic discover;
        link_up=0; dllp_valid=0; feature_enable=1;
        @(negedge clk); link_up=1;
        @(negedge clk);
        if (packet!==32'h01000002 || feature_valid || dl_up) $fatal(1,"feature restart");
    endtask
    // Test each finite field alone, all six together and all infinite.
    task automatic silence(input int rate, input logic [5:0] finite);
        int deadline;
        deadline=15000<<rate;
        pclk_rate=5'(rate); link_up=0; feature_enable=0; in_l0=1;
        @(negedge clk); link_up=1;
        @(negedge clk);
        for (int i=0;i<3;i++)
            dllp[32*i+:32]=fc_packet(FC1,2'(i),12'(finite[2*i]),16'(finite[2*i+1]),0,0);
        dllp_valid=7;
        advance(8'h40); dllp_valid=0;
        advance(8'h50); advance(8'h60);
        dllp[7:0]=8'hc0; dllp_valid=1;
        advance(8'hc0); dllp_valid=0;
        advance(8'hd0); advance(8'he0);
        if (!dl_active) $fatal(1,"FC startup");
        // The last DLLP arrived two clocks before DL_Active.
        repeat(deadline-3) begin
            if (fc_timeout!==0) $fatal(1,"early timeout at rate %0d",rate);
            @(negedge clk);
        end
        if (fc_timeout!==(finite!=0)) $fatal(1,"timeout rate=%0d fields=%b",rate,finite);
        if (rate==0 && finite!=0) begin
            // An ACK in the last slot cancels expiry and starts a fresh period.
            dllp={ack_packet(0,12'hfff),64'b0}; dllp_valid=4;
            #1; if (fc_timeout) $fatal(1,"ACK on deadline");
            @(negedge clk); dllp_valid=0;
            repeat(deadline-1) begin
                if (fc_timeout) $fatal(1,"shortened period");
                @(negedge clk);
            end
            if (!fc_timeout) $fatal(1,"missing timeout after ACK");
        end
        @(negedge clk);
        if (fc_timeout || fc_error || !dl_active) $fatal(1,"timeout must only request Recovery");
    endtask
    initial begin
        repeat(2) @(negedge clk);
        rst_n=1; link_up=1; in_l0=1; link_disable=1;
        for (int i=0;i<2;i++) begin
            feature_enable=i;
            update(32'h01008002);
            update(32'h00104040);
            if (valid || dl_up || feature_valid || |dut.seen) $fatal(1,"started while disabled");
        end
        link_disable=0;
        @(negedge clk);
        if (packet!==32'h01000002) $fatal(1,"feature vector");
        update(32'h01000002);
        if (packet!==32'h01008002 || !scaled) $fatal(1,"feature ACK");
        update(32'h01008002);
        if (packet!==32'h40104240) $fatal(1,"PH and PD scale 1");
        // HdrScale=10, DataScale=11 gives 4 headers and 16 payload units.
        // NP uses 16 headers and 4 data credits. Cpl advertises infinity.
        dllp={32'h00104060,32'h0160c050,32'h01708040}; dllp_valid=7;
        advance(8'h40);
        // The partner repeats a complete set while local InitFC1 is still sending.
        advance(8'h50); dllp_valid=0;
        advance(8'h60);
        if (!dl_up || dl_active || |credit_ok) $fatal(1,"FC_INIT2 status");
        dllp[31:0]=32'h017080c0; dllp_valid=1;
        advance(8'hc0); dllp_valid=0;
        advance(8'hd0); advance(8'he0);
        costs={9'd256,9'd1,9'd4};
        #1;
        if (!dl_active || credit_ok!==7) $fatal(1,"initial limits %b",credit_ok);
        // Until the PHY actually drops LinkUp an active link stays active.
        link_disable=1; consume=7;
        repeat (4) @(negedge clk);
        if (!dl_active) $fatal(1,"premature link loss");
        link_disable=0; consume=0;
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
        // A valid InitFC1 or MRInit ends discovery at that slot.
        // A later Feature ACK must have no effect on the negotiated mode.
        for (int mr=0;mr<2;mr++) begin
            discover();
            dllp_valid=7;
            dllp={32'h01008002,32'h01004040,mr ? 32'h00000001 : 32'h01004040};
            advance(FEATURE); dllp_valid=0;
            if (feature_valid || scaled || packet!==32'h40000240)
                $fatal(1,"late feature after %s changed mode",mr ? "MRInit" : "InitFC1");
            dllp_valid=3; dllp={32'b0,32'h00000060,32'h01004050};
            advance(8'h40); dllp_valid=0;
            advance(8'h50); advance(8'h60);
            if (!dl_up) $fatal(1,"lost first InitFC1");
        end

        // A stray InitFC2 before the feature ACK cannot supply PH.
        // Keep the first Feature vector, even with another ACK in the beat.
        discover();
        dllp_valid=7; dllp={32'h00008002,32'h01008002,32'h011040c0};
        advance(FEATURE);
        if (remote_features!==1 || !scaled) $fatal(1,"first ACK");
        dllp_valid=3; dllp={32'b0,32'h00104060,32'h01504050};
        advance(8'h40); dllp_valid=0;
        advance(8'h50); advance(8'h60);
        if (dl_up) $fatal(1,"FC2 accepted during discovery");

        // Slot 0 completes FI1. Slot 2 is the peer's first InitFC2.
        // Its fields must be ignored, while its presence completes FI2.
        dllp_valid=5; dllp={32'h023080c0,32'h01008002,32'h01504040};
        advance(8'h40); dllp_valid=0;
        advance(8'hc0); advance(8'hd0); advance(8'he0);
        if (!dl_active || !credit_ok[0]) $fatal(1,"FI2 behind last InitFC1");
        consume=1;
        @(negedge clk); consume=0;
        if (credit_ok[0]) $fatal(1,"ignored InitFC2 changed PH/PD");
        // At 4 GHz the extended 120 us deadline is 480000 clocks.
        // No update before the deadline. A simultaneous return is due again.
        extended_sync=1; pclk_rate=6;
        repeat(479998) @(negedge clk);
        if (valid) $fatal(1,"early extended refresh");
        @(negedge clk);
        released=1; returned=1;
        advance(8'h80); released=0;
        advance(8'h90);
        if (packet!==32'h41504280) $fatal(1,"return during refresh");
        advance(8'h80);
        in_l0=0; repeat(3) @(negedge clk);
        if (valid || !dl_active) $fatal(1,"recovery");
        in_l0=1; #1;
        advance(8'h90); advance(8'h80);
        if (valid) $fatal(1,"redundant return");
        for (int r=0;r<6;r++) silence(r,6'b1<<r);
        silence(6,6'h3f);
        silence(0,0);
        $display("PASS DLLP inactivity: 62.5 MHz through 4 GHz, deadline ACK and infinite credits");
        $display("PASS VC0: Link Disable, ordered discovery, adjacent FI1/FI2, finite and infinite pools, 30/120 us and Recovery");
        $finish;
    end
endmodule
