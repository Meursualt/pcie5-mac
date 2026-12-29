// Base 5.0, 4.2.6.4.2.1.1 and 4.2.6.4.2.2.1. Vary EQ TS2 qualification
// and check both roles against an arbitrary PIPE coefficient table.
module proof_initial_preset (
    input logic clk, bypass, gen2, qualified,
    input logic [1:0] speed,
    input logic [79:0] data,
    input logic [197:0] preset_taps,
    input logic [11:0] local_limits
);
    import pcie_pkg::*;
    logic [2:0] step=0, source, target;
    logic [3:0] hint;
    logic captured;
    logic [17:0] selected, local_taps;
    wire [2:0] requested=speed==0 ? 3 : speed==1 ? 4 : 5;
    wire legacy=requested==3 || (requested==5 && bypass);
    always_ff @(posedge clk) begin
        if (step!=6) step<=step+1'b1;
        if (step==1) begin
            source<=legacy ? (gen2 ? 2 : 1) : requested-1'b1;
            target<=requested;
        end
        if (step==2) begin
            captured<=qualified;
            hint<=source<3 ? data[54:51] : data[62:59];
        end
        if (step==3) begin
            local_taps<=preset_taps[18*4+:18];
            selected<=preset_taps[18*(hint>10 ? 4 : hint)+:18];
        end
    end

    for (genvar rp=0;rp<2;rp++) begin : role
        wire [5:0] state=step==0 ? DET_QUIET : step==1 ? RC_LOCK :
                         step==2 ? RC_CONFIG : step==3 ? RC_SPEED :
                         step==4 && !rp ? EQ0 : EQ1;
        // The RP uses its local P4 at Gen3 even when the TS2 contains a hint.
        wire take=captured && (!rp || target!=3);
        wire [17:0] expected=take ? selected : local_taps;
        wire [3:0] code=take && !(rp && hint>10) ? hint : 4;
        wire [17:0] taps;
        wire [30:0] eq;
        wire [14:0] received;
        pcie_equalizer #(.ROOT_PORT(rp),.DYNAMIC_PRESETS(1)) dut(
            .clk,.rst_n(step!=0),.active(1'b1),.state,.gen(step<3 ? source : target),
            .proposed_gen(target),.taps_ready(1'b1),.preset_gen(step==2 && qualified ? target : 0),
            .pclk_rate(5'd4),.tx_precode(1'b0),.select_deemphasis(1'b1),.test_preset(4'd4),
            .preset_taps,.local_limits,.trained_presets(received),.ts(data),.ts2(step==2),
            .tx_ts1(1'b0),.rx_ts1(1'b0),.run(step==2 ? 4'd8 : 0),.eval_done(1'b0),
            .eval_good(1'b0),.request_eq(1'b0),.preset_exchange(step==2),
            .restore_eq(1'b0),.restart_eq(1'b0),.deemph(taps),.eq);

        always_comb if (step==4 || step==5) begin
            assert(taps==expected && eq[29:24]==expected[17:12]);
            assert(eq[6:3]==code);
            assert(eq[30]==(!rp && step==4 && code>10));
            assert(received[4*(target-3)+:4]==(take ? hint : 4'hf));
            if (!rp && step==4) begin
                assert(eq[1:0]==0);
                assert({eq[21:16],eq[13:8]}==expected[11:0]);
            end else begin
                assert(eq[1:0]==1);
                assert({eq[21:16],eq[13:8]}==local_limits);
            end
        end
    end
    always_comb if (step==5) begin
        cover(!captured && hint==6 && target==5);
        cover(captured && source<3 && target==3 && hint==10);
        cover(captured && source<3 && target==5 && hint==11);
        cover(captured && source==3 && target==4 && hint==12);
        cover(captured && source==4 && target==5 && hint==15);
    end
endmodule
