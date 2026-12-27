// Compare the x16 parallel decoder with a serial receiver for any
// entering state, any set of valid slots and all 32-bit DLLP contents.
module proof_flow (
    input logic clk, rst_n, link_up, link_disable, in_l0, feature_enable, grant, received_tlp,
    input logic [7:0] dllp_valid,
    input logic [255:0] dllp
);
    wire dl_up, scaled, fc_error;
    pcie_flow #(.ND(8)) dut(.*,.old_post(1'b0),.posted_full(1'b0),.extended_sync(1'b0),.pclk_rate(5'd0),.mps(3'd0),
        .consume(3'd0),.released(3'd0),.costs(27'd0),.returned(27'd0),
        .credit_ok(),.valid(),.dl_active(),.feature_valid(),.have_fc(),.remote_features(),.packet());

    // Check both ends of the state machine across the clock edge.
    logic check_state=0;
    logic [2:0] expected;
    always_ff @(posedge clk) begin
        check_state<=!rst_n || !link_up || dut.state==0 || dut.state==4;
        if (!rst_n || !link_up) expected<=0;
        else if (dut.state==4) expected<=4;
        else expected<=link_disable ? 0 : feature_enable ? 1 : 2;
    end
    always_comb if (check_state) assert(dut.state==expected);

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
                            if (scaled && {p[15:14],p[21:20]}!={dut.hs[c],dut.ds[c]}) bad=1;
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
