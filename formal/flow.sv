// Compare eight simultaneous DLLPs with serial processing and check
// the inactivity timer using an independent reference clock.
module proof_flow (
    input logic clk, rst_n, link_up, link_disable, in_l0, tx_hold, feature_enable, grant, received_tlp,
    input logic [2:0] rate,
    input logic [7:0] dllp_valid,
    input logic [255:0] dllp
);
    wire dllp_enabled, dl_up, feature_valid, fc_error, fc_timeout, valid;
    wire [22:0] remote_features;
    wire tx_enabled=in_l0 && !tx_hold;
    pcie_flow #(.ND(8)) dut(.*,.both_due(),.old_post(1'b0),.posted_full(1'b0),.extended_sync(1'b0),.pclk_rate(5'(rate)),.mps(3'd0),
        .consume(3'd0),.released(3'd0),.costs(27'd0),.returned(27'd0),
        .credit_ok(),.dl_active(),.scaled(),.have_fc(),.packet());

    // Count down 240 us in 4 GHz units. PCLK can change outside L0.
    logic timing=0, previous_l0;
    logic [2:0] previous_rate;
    logic [19:0] left;
    wire [19:0] quantum=20'd64 >> rate;
    wire [2:0] finite;
    for (genvar i=0;i<3;i++)
        assign finite[i]=!dut.pool[i].inf_h || !dut.pool[i].inf_d;
    wire monitor=link_up && dut.state!=0 && in_l0 && |finite && dllp_valid==0;
    always_ff @(posedge clk) begin
        previous_rate<=rate;
        previous_l0<=in_l0;
        if (!rst_n || !monitor) begin left<=960000; timing<=1; end
        else left<=left==quantum ? 960000 : left-quantum;
    end
    always_comb begin
        assume(rate<=6);
        if (timing) begin
            if (previous_l0 && in_l0) assume(rate==previous_rate);
            assert(previous_rate<=6 && (previous_l0 || left==960000));
            assert(left>0 && left+(26'(dut.quiet)<<(6-previous_rate))==960000);
            assert(fc_timeout==(monitor && left==quantum));
        end
    end

    for (genvar r=0;r<=6;r++)
        always_comb cover(timing && monitor && rate==r && left<960000);

    // A transmit pause freezes the refresh clock and queues both updates.
    logic paused=0;
    logic [18:0] saved_timer;
    always_ff @(posedge clk) begin
        paused<=rst_n && link_up && dut.state==4 && !tx_enabled;
        saved_timer<=dut.timer;
    end
    always_comb begin
        if (!tx_enabled) assert(!valid && !dut.refresh);
        if (paused) begin
            assert(dut.timer==saved_timer && dut.due==3);
            if (link_up && tx_enabled) assert(valid);
        end
        cover(timing && monitor && tx_hold && dut.state==1 && left<960000);
        cover(timing && monitor && paused && tx_enabled && left<960000);
    end

    // Check both ends of the state machine across the clock edge.
    logic check_state=0;
    logic [2:0] expected;
    always_ff @(posedge clk) begin
        check_state<=!rst_n || !link_up || dut.state==0 || dut.state==4;
        if (!rst_n || !link_up) expected<=0;
        else if (dut.state==4) expected<=4;
        else expected<=link_disable ? 0 : feature_enable ? 1 : 2;
    end
    always_comb if (check_state) begin
        assert(dut.state==expected);
        assert(dllp_enabled==(link_up && expected!=0));
    end
    always_comb begin
        if (dl_up) assert(dllp_enabled);
        if (dut.state==1 || dut.state==2) assert(dllp_enabled==link_up && !dl_up);
        cover(timing && dllp_enabled && !dl_up && link_disable);
        cover(timing && !dllp_enabled && link_up && link_disable && |dllp_valid);
    end

    always_comb begin : serial
        logic [31:0] p, limit[0:2];
        logic [2:0] pending, capture, replace_fc;
        logic [22:0] features;
        logic discover, first, second, confirmed, recorded, bad;
        logic [1:0] c;
        discover=dut.state==1;
        first=dut.state==2;
        second=dut.state==3;
        confirmed=second && received_tlp;
        pending=~dut.seen;
        recorded=0; features=0; capture=0; replace_fc=0; bad=0;
        for (int i=0;i<3;i++) limit[i]=0;
        for (int j=0;j<8;j++) begin
            p=dllp[32*j+:32];
            c=p[5:4];
            if (dllp_valid[j]) begin
                if (discover) begin
                    if (p[7:0]==8'h02 && !recorded) begin
                        features={p[14:8],p[23:16],p[31:24]};
                        recorded=1;
                    end
                    if (p[7:0] inside {8'h01,8'h40,8'h50,8'h60} || (p[7:0]==8'h02 && p[15])) begin
                        discover=0;
                        first=1;
                    end
                end
                if (first && pending==0) begin first=0; second=1; end
                case (p[7:0])
                    8'h40,8'h50,8'h60,8'hc0,8'hd0,8'he0: begin
                        if (first) begin
                            pending[c]=0;
                            capture[c]=1;
                            limit[c]=p;
                        end else if (second && p[7]) confirmed=1;
                    end
                    8'h80,8'h90,8'ha0: begin
                        if (second) confirmed=1;
                        if (dl_up) begin
                            if (feature_valid && remote_features[0] &&
                                {p[15:14],p[21:20]}!={dut.hs[c],dut.ds[c]}) bad=1;
                            else begin replace_fc[c]=1; limit[c]=p; end
                        end
                    end
                    default: ;
                endcase
            end
        end
        if (dut.state==1) begin
            assert(dut.finish_feature==!discover);
            assert(dut.feature_rx==recorded);
            assert(dut.features==features);
        end
        assert(dut.saw_second==confirmed);
        assert(dut.init==capture);
        assert(dut.update==replace_fc);
        assert(fc_error==bad);
        for (int i=0;i<3;i++)
            if (capture[i] || replace_fc[i]) assert(dut.advert[i]==limit[i]);
    end
endmodule
