// Elapsed time per input edge in quarter ns. During a handover the
// board can present any period between the requested and confirmed ones.
module proof_tick (
    input logic clk, rst_n, clock_request,
    input logic [4:0] timer_pclk, pclk_rate,
    input logic [6:0] period
);
    wire tick_us, cpl_tick_us;
    pcie_tick dut(.*);
    wire [11:0] cfg=dut.us[0].fraction, normal=dut.us[1].fraction;
    wire [6:0] old_qns=7'd64>>timer_pclk;
    wire [6:0] new_qns=clock_request ? 7'd64>>pclk_rate : old_qns;
    wire [6:0] small_qns=old_qns<new_qns ? old_qns : new_qns;
    wire [6:0] large_qns=old_qns<new_qns ? new_qns : old_qns;
    logic first=1;
    always_comb begin
        if (first) assume(!rst_n);
        assume(timer_pclk<=6 && pclk_rate<=6);
        assume(large_qns<=16*small_qns);
        assume(period>=small_qns && period<=large_qns);
    end
    // Measure the actual increments from successive residues and carries.
    logic [11:0] prev_cfg, prev_normal;
    logic prev_tick, prev_cpl_tick, valid;
    logic [6:0] elapsed;
    logic stable;
    wire [12:0] cfg_step={1'b0,cfg}+(prev_tick ? 13'd4000 : 0)-prev_cfg;
    wire [12:0] cpl_step={1'b0,normal}+(prev_cpl_tick ? 13'd4000 : 0)-prev_normal;
    always_ff @(posedge clk) begin
        first<=0;
        valid<=rst_n;
        prev_cfg<=cfg;
        prev_normal<=normal;
        prev_tick<=tick_us;
        prev_cpl_tick<=cpl_tick_us;
        elapsed<=period;
        stable<=old_qns==new_qns;
        if (!first && rst_n) begin
            assert(cfg<4000 && normal<4000);
            if (valid) begin
                assert(cfg_step<=elapsed && cfg_step*16>=elapsed);
                assert(cpl_step*2>=elapsed && cpl_step<=elapsed*8);
                if (stable) assert(cfg_step==elapsed && cpl_step==elapsed);
                cover(cfg_step*16==elapsed && cpl_step*2==elapsed);
                cover(cfg_step==elapsed && cpl_step==elapsed*8);
            end else assert(cfg==0 && normal==0);
        end
    end
endmodule
