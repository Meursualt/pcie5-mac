// Exercise per-speed transmitter memory with different starting and
// final settings, including a reserved initial identifier and explicit FIR.
module tb_eq_cache;
    import pcie_pkg::*;
    bit clk, rst_n, ts2, preset_exchange, restore_eq, restart_eq;
    bit [2:0] gen=1, proposed_gen;
    bit [5:0] state=DET_QUIET;
    bit [79:0] ts;
    wire [17:0] taps[0:1];
    wire [30:0] fields[0:1];
    wire [14:0] received[0:1];
    localparam int EP=0, RP=1;
    bit phase0;
    always #5 clk=!clk;
    for (genvar rp=0;rp<2;rp++) begin : port
        pcie_equalizer #(.ROOT_PORT(rp),.GEN3_RX_HINT(3'd2)) lane(
            .clk,.rst_n,.active(1'b1),.state(!rp && phase0 ? pcie_pkg::EQ0 : state),
            .gen,.proposed_gen,.pclk_rate(5'd3),
            .taps_ready(1'b1),.preset_gen(preset_exchange ? proposed_gen : 3'd0),
            .tx_precode(1'b0),.select_deemphasis(1'b1),.test_preset(4'd4),.trained_presets(received[rp]),
            .ts,.ts2,.run(4'd8),.tx_ts1(1'b0),.rx_ts1(1'b0),.eval_done(1'b0),.eval_good(1'b0),
            .deemph(taps[rp]),.eq(fields[rp]),
            .request_eq(1'b0),.preset_exchange,.restore_eq,.restart_eq);
    end
    task automatic start_rate(input logic [2:0] g, input logic [3:0] hint,
                              input logic [17:0] expected);
        state=RC_CONFIG; proposed_gen=g; preset_exchange=1; ts2=1;
        ts=0;
        if (gen<3) ts[55:48]={1'b1,hint,3'b0};
        else ts[63:56]={1'b1,hint,3'b0};
        @(negedge clk);
        state=RC_SPEED; gen=g; preset_exchange=0; ts2=0; ts=0;
        @(negedge clk);
        state=EQ1; phase0=1;
        #1;
        if (taps[RP]!==expected || fields[RP][6:3]!==(g==3 || hint>10 ? 4'd4 : hint))
            $fatal(1,"initial setting G%0d P%0d",g,fields[RP][6:3]);
        if (hint>10) begin
            if (fields[EP][6:3]!==hint || fields[EP][30]!==1'b1 || taps[EP]!==expected ||
                received[EP][4*(g-3)+:4]!==hint || received[RP][4*(g-3)+:4]!==hint)
                $fatal(1,"reserved P%0d capture or EP Phase 0",hint);
        end
        @(negedge clk); phase0=0; #1;
        if (fields[EP][6:3]!==hint || fields[EP][30]!==1'b0) $fatal(1,"EP Phase 1 G%0d",g);
        @(negedge clk);
    endtask
    task automatic finish_rate(input logic [3:0] setting, input logic use_fir);
        state=EQ2; ts[49:48]=2; ts[55]=!use_fir; ts[54:51]=setting;
        if (use_fir) begin ts[61:56]=3; ts[69:64]=30; ts[77:72]=7; end
        @(negedge clk); state=EQ3; ts=0;
        @(negedge clk); state=RC_LOCK;
        @(negedge clk);
    endtask
    task automatic check_rate(input int g, input logic [3:0] hint,
        input logic [17:0] tuned, initial_value);
        gen=g; state=RC_SPEED; restore_eq=1;
        @(negedge clk); restore_eq=0; state=RC_LOCK; #1;
        if (taps[RP]!==tuned) $fatal(1,"cached tune G%0d",g);
        restart_eq=1; @(negedge clk); restart_eq=0; state=EQ1; #1;
        if (fields[RP][6:3]!==hint || taps[RP]!==initial_value) $fatal(1,"redo G%0d",g);
        @(negedge clk);
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        start_rate(3,6,{6'd0,6'd40,6'd0}); finish_rate(7,0);
        start_rate(4,6,{6'd0,6'd35,6'd5}); finish_rate(0,1);
        start_rate(5,15,{6'd0,6'd40,6'd0}); finish_rate(8,0);
        if (received[RP]!=={3'd2,12'hf6f}) $fatal(1,"per-rate negotiated presets");
        check_rate(3,4,{6'd8,6'd28,6'd4},{6'd0,6'd40,6'd0});
        check_rate(4,6,{6'd7,6'd30,6'd3},{6'd0,6'd35,6'd5});
        check_rate(5,4,{6'd5,6'd30,6'd5},{6'd0,6'd40,6'd0});
        state=RC_LOCK; gen=3; @(negedge clk);
        start_rate(4,12,{6'd0,6'd40,6'd0});
        // A legacy EQ TS2 on the direct Gen1 to Gen5 path carries its
        // preset in Symbol 6. Keep the received value separate from P4.
        state=RC_LOCK; gen=1; @(negedge clk);
        start_rate(5,11,{6'd0,6'd40,6'd0}); finish_rate(6,0);
        check_rate(5,4,{6'd0,6'd35,6'd5},{6'd0,6'd40,6'd0});
        // Ignore a P6 value without a qualifying EQ TS2 run.
        state=RC_LOCK; gen=4; @(negedge clk);
        state=RC_CONFIG; ts2=1; ts[63:56]=8'hb0; @(negedge clk);
        state=RC_SPEED; gen=5; ts2=0; @(negedge clk);
        state=EQ1; #1;
        if (fields[RP][6:3]!=4 || taps[RP]!=={6'd0,6'd40,6'd0} || received[RP]!=={3'd2,12'hbcf})
            $fatal(1,"unqualified lane reused stale preset");
        $display("PASS Gen3/4/5 EQ cache, RP P4, EP reserved echo, direct Gen5, missing Lane, redo");
        $finish;
    end
endmodule
