// Base 5.0 section 4.2.13.2. Check the lifetime of a programmed
// error limit and the setup deadline across arbitrary PHY delays.
module proof_margin #(parameter bit ROOT=0) (
    input logic clk, rst_n, tick_us, dl_active, in_l0, in_recovery, retimer,
    input logic [2:0] gen,
    input logic [15:0] control,
    input logic rx_valid,
    input logic [14:0] rx_cmd,
    input logic [1:0] phy_status,
    input logic clear_done, margin_idle,
    input logic [6:0] samples,
    input logic [5:0] errors
);
    wire [15:0] status;
    wire [14:0] tx_cmd;
    wire [11:0] phy_control;
    pcie_margin #(.ROOT_PORT(ROOT)) dut(.*);

    logic started=0, tracked, check_stop, over, setting;
    logic [5:0] next_limit, current_limit;
    logic [16:0] remaining;
    wire local_set=in_l0 && gen>=4 && control[6:3]==4'b0010 &&
                   control[2:0]==(ROOT ? 1 : 6) && control[15:14]==3;
    wire interrupted=!rst_n || !dl_active || dut.terminate;
    wire running=dut.phase==2 && dut.execution==2;
    wire normal=dut.local_cmd && dut.normal;
    wire [6:0] magnitude=control[5:3]==3 ? {1'b0,control[13:8]} : control[14:8];
    wire observe=!interrupted && tracked && running && !dut.clearing &&
                 !dut.new_step && !(dut.local_cmd && control[5:3]==2);
    always_ff @(posedge clk) begin
        started<=1;
        if (interrupted || !in_l0) next_limit<=4;
        else if (local_set) next_limit<=control[13:8];
        // Set during an ongoing step has undefined behavior. Resume
        // checking the active limit on the next distinct step.
        if (interrupted || local_set || normal) tracked<=0;
        else if (dut.new_step) begin
            tracked<=1;
            current_limit<=next_limit;
        end
        // Both default profiles allow 32 steps. Count down from
        // command acceptance, including time spent stopping an old step.
        if (interrupted || normal) setting<=0;
        else if (dut.new_step) begin
            setting<=(magnitude<=32);
            remaining<=99999;
        end else if ((dut.phase==1 && |phy_status) || (tick_us && remaining==1)) setting<=0;
        else if (tick_us && setting) remaining<=remaining-1'b1;
        check_stop<=observe;
        over<=errors>current_limit;
    end
    always_comb if (!started) assume(!rst_n);
    always_comb if (started) begin
        assert(next_limit==(dut.limit_set ? dut.limit : 4));
        if (tracked) assert(dut.have_step && dut.limit==current_limit);
        assert(phy_control[0]==(dut.phase==1 || dut.phase==2));
        if (check_stop) begin
            if (over) assert(dut.phase==3 && dut.execution==0 && phy_control==0);
            else assert(running);
        end
        assert(dut.setting==setting);
        if (setting) begin
            assert(remaining!=0);
            assert(18'(remaining)+dut.elapsed==99999);
        end
        if (observe && in_l0 && gen>=4) begin
            cover(next_limit==4 && current_limit==7 && errors==5);
            cover(current_limit==4 && errors==4);
            cover(current_limit==4 && errors==5);
        end
    end
endmodule
