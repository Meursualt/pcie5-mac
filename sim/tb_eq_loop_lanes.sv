// Enhanced Gen5 loopback selects one lane. The other received an ordinary
// Loopback EQ TS1 too, but its preset must not leak into the noise pattern.
module tb_eq_loop_lanes #(parameter bit ROOT=0, DYNAMIC=0);
    import pcie_pkg::*;
    localparam logic [5:0] FS=DYNAMIC ? 50 : 40;
    localparam logic [17:0] P4={6'd0,FS,6'd0};
    localparam logic [17:0] P7=DYNAMIC ? {6'd10,6'd35,6'd5} : {6'd8,6'd28,6'd4};
    bit clk, rst_n, valid;
    bit [5:0] state=DET_QUIET;
    bit [2:0] gen=1;
    bit [1:0] active=3;
    bit [197:0] taps;
    wire [17:0] deemph[2];
    wire [30:0] eq[2];
    always #1 clk=!clk;
    for (genvar i=0;i<2;i++) begin : lane
        wire [7:0] ctrl=i==0 ? 8'h64 : 8'h04;
        wire [7:0] hint=i==0 ? 8'hb8 : 8'hb0;
        wire [79:0] source={{3{TS1_ID}},hint,ctrl,8'h3e,8'd32,PAD,PAD,COM};
        wire [79:0] last;
        wire [3:0] run;
        wire ts2;
        pcie_ts_watch watch(
            .clk,.rst_n,.clear(state!=pcie_pkg::CFG_WIDTH_START),.legacy(gen<3),
            .check_retimers(1'b0),.state,.os_valid(valid),.inverted(1'b0),
            .pad_link(1'b1),.pad_lane(1'b1),.os_kind(pcie_pkg::OS_TS1),
            .ts(source),.keep(4'b0),.run,.ts2,.last);
        pcie_equalizer #(.ROOT_PORT(ROOT),.DYNAMIC_PRESETS(DYNAMIC)) tuner(
            .clk,.rst_n,.state,.active(active[i]),.gen,.proposed_gen(3'd5),.taps_ready(1'b1),.preset_gen(3'd0),
            .pclk_rate(5'd4),.tx_precode(1'b0),.select_deemphasis(1'b0),
            .test_preset(4'd4),.preset_taps(taps),.local_limits({6'd12,FS}),
            .ts(last),.ts2,.run,.tx_ts1(1'b0),.rx_ts1(valid),.eval_done(1'b0),.eval_good(1'b0),
            .request_eq(1'b0),.preset_exchange(1'b0),.restore_eq(1'b0),.restart_eq(1'b0),
            .eq(eq[i]),.deemph(deemph[i]));
    end
    initial begin
        repeat(2) @(negedge clk);
        rst_n=1; state=CFG_WIDTH_START;
        repeat(2) begin valid=1; @(negedge clk); valid=0; repeat(3) @(negedge clk); end
        state=LB_EIOS; active=1; @(negedge clk);
        state=LB_CHANGE; gen=5;
        // Dynamic coefficients only become available after the speed change.
        repeat(4) @(negedge clk);
        taps[18*4+:18]=P4; taps[18*6+:18]={6'd0,6'd44,6'd6}; taps[18*7+:18]=P7;
        repeat(4) @(negedge clk);
        if (deemph[0]!==P7 || deemph[1]!==P4) $fatal(1,"taps before EQ");
        for (int phase=ROOT ? EQ1 : EQ0;phase<=EQ3;phase++) begin
            state=phase;
            @(negedge clk);
            if (deemph[0]!==P7 || (phase<=EQ1 && eq[0][6:3]!=7))
                $fatal(1,"phase %0d test lane taps=%h",phase,deemph[0]);
            if (deemph[1]!==P4) $fatal(1,"phase %0d noise lane taps=%h",phase,deemph[1]);
        end
        state=LB_ENTRY; @(negedge clk); state=LB_ACTIVE; @(negedge clk);
        if (deemph[0]!==P7 || deemph[1]!==P4) $fatal(1,"loopback taps");
        $display("PASS RP=%b dynamic=%b Gen5 loopback P7, noise P4 through Active",ROOT,DYNAMIC);
        $finish;
    end
endmodule
