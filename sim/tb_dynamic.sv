// Complete per-lane preset discovery, transmitter adjustment and receiver
// evaluation over the same bidirectional PIPE message bus.
module tb_dynamic;
    import pcie_pkg::*;
    bit clk, rst_n, phy_status, rate_ready;
    bit [2:0] gen=1;
    bit [5:0] state=DET_QUIET;
    bit [79:0] ts;
    bit [3:0] run;
    wire [4:0] pclk_rate=gen-1;
    wire [7:0] model_tx, m2p;
    bit boot=1;
    bit [7:0] start_data;
    wire [7:0] p2m=boot ? start_data : model_tx;
    wire [11:0] peer_limits, local_limits;
    wire [197:0] preset_taps;
    wire [17:0] deemph;
    wire [30:0] eq;
    wire eval_req, eval_reject, eval_good, eval_done, accepted, limits_ready, presets_ready;
    int cycles, last_taps, observations;
    bit invalid;
    bit [17:0] previous;
    always #2 clk=!clk;

    pipe_sideband #(.PIN(1),.DYNAMIC_PRESETS(1),.REJECT_EVALS(3)) model(
        .clk,.rst_n,.gen,.link_up(1'b1),.m2p,.p2m(model_tx),.limits_ready);
    pcie_pipe_bus #(.DYNAMIC_PRESETS(1),.MIN_FOM(121)) bus(
        .tx_eq_phase(state==EQ2),
        .clk,.rst_n,.phy_status,.rate_ready,.gen,.pclk_rate,.m2p,.p2m,
        .presets_ready,.preset_taps,.local_limits,.deemph,.peer_limits,
        .eval_req,.eval_reject,.eval_phase(state==EQ3),.eval_good,.eval_done,
        .polarity(1'b0),.align_blocks(1'b0),.elastic_reset(1'b0),
        .tx_margin(3'd0),.margin_control(12'd0));
    pcie_equalizer #(.ROOT_PORT(1),.DYNAMIC_PRESETS(1)) eq_lane(
        .clk,.rst_n,.gen,.proposed_gen(gen),.pclk_rate,.state,.active(1'b1),
        .ts,.run,.ts2(1'b0),.tx_ts1(1'b1),.rx_ts1(1'b1),.taps_ready(presets_ready),.preset_gen(3'd0),.tx_precode(1'b0),.select_deemphasis(1'b1),
        .test_preset(4'd0),.request_eq(1'b0),.preset_exchange(1'b0),
        .restart_eq(1'b0),.restore_eq(1'b0),.eval_req,.eval_reject,.eval_good,.eval_done,.accepted,
        .preset_taps,.local_limits,.peer_limits,.deemph,.eq);

    always @(posedge clk) begin
        cycles++;
        if (cycles>30000) $fatal(1,"timeout Gen%0d, state=%0d",gen,state);
        previous<=model.taps;
        if (previous!=model.taps) last_taps=cycles;
        if (model.phase==2 && model.commit && model.addr==6) begin
            if (m2p[2] && (model.evaluating || m2p[0])) $fatal(1,"InvalidRequest overlaps RxEqEval");
            if (invalid && !m2p[2] && !m2p[0]) $fatal(1,"early InvalidRequest clear");
            invalid<=m2p[2];
        end
        if (eval_done) begin
            observations++;
            if (eval_good!==(observations%4==0)) $fatal(1,"FOM threshold");
        end
    end

    task automatic adjustment(input bit use_preset, input int p, input bit reject);
        logic [17:0] prior;
        prior=deemph;
        ts[55]=use_preset; ts[54:51]=4'(p);
        run=2; @(negedge clk); run=0;
        if (eq[30]!==reject || (reject && deemph!==prior))
            $fatal(1,"rejection Gen%0d P%0d",gen,p);
        if (!reject) begin
            if (deemph!==(use_preset ? model.preset(4'(p),model.fs,model.lf) : {ts[77:72],ts[69:64],ts[61:56]}))
                $fatal(1,"Gen%0d P%0d use=%b actual %h PHY %h table %h input %h",gen,p,use_preset,
                       deemph,model.preset(4'(p),model.fs,model.lf),preset_taps[18*p+:18],ts[79:48]);
            repeat(16) @(negedge clk);
            if (model.taps!==deemph) $fatal(1,"TxDeemph not applied");
        end
    endtask

    task automatic rate(input int g, fs, lf);
        gen=3'(g); state=RC_SPEED; rate_ready=0; @(negedge clk);
        wait(limits_ready); @(negedge clk);
        if (local_limits!=={6'(lf),6'(fs)} || presets_ready || model.queries!=0)
            $fatal(1,"local limits before PhyStatus");
        phy_status=1; @(negedge clk); phy_status=0; rate_ready=1;
        wait(presets_ready); @(negedge clk);
        if (model.queries!=11 || model.taps!==model.preset(4,fs,lf) ||
            cycles-last_taps<(16<<pclk_rate)) $fatal(1,"premature electrical idle exit");
        // A fixed compliance index must track the table after each
        // rate change, even if the index itself never toggles.
        state=POLL_COMPLIANCE; repeat(16) @(negedge clk);
        if (model.taps!==model.preset(0,fs,lf)) $fatal(1,"compliance P0");
        state=EQ1; repeat(16) @(negedge clk);
        if ({eq[21:16],eq[13:8]}!==local_limits) $fatal(1,"FS/LF advertising");
        state=EQ2; ts=0; ts[49:48]=2;
        for (int p=0;p<11;p++) adjustment(1,p,0);
        adjustment(1,12,1);
        ts[54:51]=6; run=1; @(negedge clk);
        if (!eq[30] || eq[6:3]!=12 || model.taps!==deemph)
            $fatal(1,"one TS1 replaced the rejected preset");
        ts[61:56]=fs/4+1; ts[69:64]=fs-ts[61:56]; adjustment(0,0,1);
        ts[61:56]=0; ts[69:64]=fs-1; adjustment(0,0,1);
        ts[77:72]=(fs-lf)/2+1; ts[69:64]=fs-ts[77:72]; adjustment(0,0,1);
        ts[77:72]=(fs-lf)/2; ts[69:64]=fs-ts[77:72]; run=1;
        @(negedge clk);
        if (!eq[30] || eq[29:24]!=(fs-lf)/2+1 || eq[21:16]!=fs-(fs-lf)/2-1)
            $fatal(1,"one TS1 replaced rejected coefficients");
        adjustment(0,0,0);

        state=EQ3; ts=0; ts[49:48]=3; ts[54:51]=4; run=2;
        // P4, P5, P6 score below threshold. The partner rejects P7.
        for (int preset=5;preset<=7;preset++) begin
            wait(eq[6:3]==preset); @(negedge clk); ts[54:51]=preset;
        end
        ts[78]=1;
        wait(eq[6:3]==6); @(negedge clk);
        ts[54:51]=6; ts[78]=0;
        wait(invalid);
        if (model.evaluations[g]!=3) $fatal(1,"evaluated a rejected preset");
        wait(accepted); @(negedge clk); run=0;
        if (model.evaluations[g]!=4 || invalid || eq[6:3]!=6) $fatal(1,"P6 reevaluation");
        state=RC_LOCK; repeat(12) @(negedge clk);
    endtask

    initial begin
        phy_status=1;
        repeat(4) @(negedge clk); rst_n=1;
        repeat(3) begin
            @(negedge clk);
            if (m2p!=0) $fatal(1,"message bus active during initialization");
        end
        // Load Gen3 via RX Status first. The PHY later replaces the pair via TX Status.
        phy_status=0;
        start_data=8'h10; @(negedge clk);
        start_data=6;     @(negedge clk);
        start_data=32;    @(negedge clk);
        start_data=8'h20; @(negedge clk);
        start_data=7;     @(negedge clk);
        start_data=10;    @(negedge clk);
        if (m2p!==8'h50 || bus.live[63:48]!==16'h0a20)
            $fatal(1,"lost first PHY status group");
        boot=0; @(negedge clk);
        rate(3,36,12); rate(4,44,14); rate(5,52,16);
        $display("PASS dynamic PHY: 33 preset queries, 3 FS/LF pairs, twelve FOM observations and P7 rejection");
        $finish;
    end
endmodule
