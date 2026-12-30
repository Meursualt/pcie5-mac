// Base 5.0 section 2.6.1.1, Table 3-2 and section 5.3.2.1.
// Track a balance per pool in single credits, adding changes in the
// peer's raw advertisement. Multi-slot event selection is in flow.sv.
module proof_credits (
    input logic clk, rst_n, link_up, link_disable, in_l0, feature_enable, grant, received_tlp,
    input logic [2:0] mps, request,
    input logic [26:0] costs,
    input logic dllp_valid,
    input logic [31:0] dllp
);
    wire [2:0] credit_ok, consume=credit_ok & request;
    wire have_fc, dl_up, dl_active, scaled, feature_valid;
    wire [22:0] remote_features;
    pcie_flow dut(.*,.both_due(),.dllp_enabled(),.tx_enabled(in_l0),.fc_timeout(),.old_post(1'b0),.posted_full(1'b0),.extended_sync(1'b0),.pclk_rate(5'd0),
        .released(3'd0),.returned(27'd0),.valid(),.fc_error(),.packet());

    // Each cost is below half the modulus. If the balance is too
    // small, modular subtraction would exceed the half-range bound.
    function automatic logic fits(input logic [15:0] balance, input logic [8:0] cost,
                                  input logic [1:0] code, input logic header);
        logic [15:0] n, half;
        case (code)
            3: begin n=header ? balance[11:0] : balance; half=header ? 2048 : 32768; end
            2: begin n=header ? balance[9:0] : balance[13:0]; half=header ? 512 : 8192; end
            default: begin n=header ? balance[7:0] : balance[11:0]; half=header ? 128 : 2048; end
        endcase
        return n>=cost && n<=half+cost;
    endfunction
    function automatic logic [4:0] factor(input logic [1:0] scale);
        return scale==3 ? 16 : scale==2 ? 4 : 1;
    endfunction

    logic started=0;
    always_ff @(posedge clk) started<=1;
    wire [7:0] raw_h={dllp[13:8],dllp[23:22]};
    wire [11:0] raw_d={dllp[19:16],dllp[31:24]};
    wire negotiated=feature_valid && remote_features[0];
    wire [2:0] enough, nonzero;
    for (genvar c=0;c<3;c++) begin : account
        logic [1:0] hs, ds;
        logic infinite_h, infinite_d;
        logic [7:0] last_h;
        logic [11:0] last_d;
        logic [11:0] headers;
        logic [15:0] data;
        wire [8:0] cost=costs[9*c+:9];
        wire [8:0] maximum=c==1 ? 9'd1 : 9'd8<<mps;
        wire [1:0] init_h=negotiated ? dllp[15:14] : 0;
        wire [1:0] init_d=negotiated ? dllp[21:20] : 0;
        assign nonzero[c]=hs!=0 && ds!=0;
        wire update=dl_up && dllp_valid && dllp[7:0]==(8'h80+c*16) &&
                    (!negotiated || (dllp[15:14]==hs && dllp[21:20]==ds));
        wire update_h=update && !infinite_h;
        wire update_d=update && !infinite_d;
        logic stalled;
        logic [8:0] waiting_cost;
        always_ff @(posedge clk) begin
            stalled<=rst_n && dl_active && request[c] && !credit_ok[c] && update;
            waiting_cost<=cost;
        end
        always_ff @(posedge clk) begin
            if (!rst_n || !link_up) begin
                hs<=0; ds<=0; infinite_h<=0; infinite_d<=0;
                last_h<=0; last_d<=0; headers<=0; data<=0;
            end else if (dut.init[c]) begin
                hs<=init_h; ds<=init_d;
                infinite_h<=raw_h==0; infinite_d<=raw_d==0;
                last_h<=raw_h; last_d<=raw_d;
                headers<=raw_h*factor(init_h);
                data<=raw_d*factor(init_d);
            end else begin
                if (update_h) last_h<=raw_h;
                if (update_d) last_d<=raw_d;
                headers<=headers+(update_h ? (raw_h-last_h)*factor(hs) : 0)-consume[c];
                data<=data+(update_d ? (raw_d-last_d)*factor(ds) : 0)-(consume[c] ? cost : 0);
            end
        end

        wire permit=infinite_h || fits(headers,1,hs,1);
        assign enough[c]=permit && (infinite_d || fits(data,maximum,ds,0));
        wire sent=rst_n && in_l0 && consume==(1<<c) && (c==1 ? cost<=1 : cost<=9'd8<<mps);
        always_comb if (started) begin
            assert(hs==dut.hs[c] && ds==dut.ds[c]);
            assert(infinite_h==dut.pool[c].inf_h && infinite_d==dut.pool[c].inf_d);
            assert(last_h*factor(hs)==dut.pool[c].h_limit);
            assert(last_d*factor(ds)==dut.pool[c].d_limit);
            assert(headers==dut.pool[c].h_limit-dut.pool[c].h_used);
            assert(data==dut.pool[c].d_limit-dut.pool[c].d_used);
            if (dut.state!=4) begin
                assert(dut.pool[c].h_used==0 && dut.pool[c].d_used==0);
            end
            assert(credit_ok[c]==(dl_active && permit && (infinite_d || fits(data,cost,ds,0))));
            cover(stalled && sent && cost==waiting_cost &&
                  scaled && hs!=ds && !infinite_h && !infinite_d);
            cover(sent && update && infinite_h && !infinite_d && |raw_h);
            cover(sent && update && !infinite_h && infinite_d && |raw_d && cost!=0);
        end
    end
    always_comb begin
        if (!started) assume(!rst_n);
        assume(mps<=5);
        if (started) begin
            assert(scaled==(negotiated && (!dl_active || &nonzero)));
            assert(have_fc==(dl_active && &enough));
            cover(rst_n && in_l0 && dl_active && !have_fc && &credit_ok && mps==5);
            cover(rst_n && in_l0 && have_fc && mps==5 && costs[8:0]==256 && consume==1 &&
                  !dut.pool[0].inf_h && !dut.pool[0].inf_d);
        end
    end
endmodule
