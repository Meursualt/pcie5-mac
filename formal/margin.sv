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

    logic started=0, tracked, check_stop, check_clear, over, setting;
    logic owed, eligible, prior_clear, seen;
    logic [5:0] next_limit, current_limit;
    logic [16:0] remaining;
    wire local_set=in_l0 && gen>=4 && control[6:3]==4'b0010 &&
                   control[2:0]==(ROOT ? 1 : 6) && control[15:14]==3;
    wire level=dut.held[3:2]==2'b01;
    wire session=dut.have_step || level || dut.clear_pending;
    wire interrupted=!rst_n || !dl_active ||
                     (session && (gen!=dut.start_gen || (!in_l0 && !in_recovery)));
    wire running=dut.phase==2 && dut.execution==2;
    wire normal=dut.local_cmd && dut.normal;
    // Track a valid Clear at the command register until the first cycle of
    // the independent error reset. A Start resets both counters and cannot pay it.
    wire enabled=in_l0 && gen>=4;
    wire busy=dut.phase==1 || dut.phase==3;
    wire request=control[15:8]==8'h55 &&
                control[6:3]==4'b0010 && (control[2:0]==0 || control[2:0]==(ROOT ? 1 : 6));
    wire accept=enabled && request && !seen;
    wire issued=level && !prior_clear;
    wire waiting=owed && !issued;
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
            remaining<=98000;
        end else if ((dut.phase==1 && |phy_status) || (tick_us && remaining==1)) setting<=0;
        else if (tick_us && setting) remaining<=remaining-1'b1;
        check_stop<=observe && !dut.clear_pending;
        eligible<=enabled;
        prior_clear<=level;
        seen<=!interrupted && request && (enabled || seen);
        owed<=!interrupted && (accept || waiting);
        check_clear<=!interrupted && (accept || waiting) && enabled && !busy && !level &&
                     !dut.new_step && !dut.expired && (!normal || dut.phase==0);
        over<=errors>current_limit;
    end
    // Retain the offset and request while a soft Stop waits for Clear.
    // A rate change or link loss cancels the request, including idle Clear.
    logic abort_q, hold_q, done_q, soft_q, stopped_q, changed_q;
    logic [11:0] saved_control;
    always_ff @(posedge clk) begin
        saved_control<=dut.held;
        abort_q<=interrupted;
        hold_q<=level && !clear_done;
        done_q<=level && clear_done;
        soft_q<=started && !interrupted && level && normal && !clear_done;
        stopped_q<=started && !interrupted && dut.phase==3 && level && clear_done;
        changed_q<=started && rst_n && dl_active && level && dut.phase==0 && gen!=dut.start_gen;
    end
    always_comb if (started) begin
        if (interrupted) assert(phy_control==0);
        if (level) assert(dut.phase!=1);
        if (abort_q) assert(dut.held==0 && !dut.clear_pending);
        if (!abort_q && hold_q) assert(dut.held==saved_control);
        if (done_q) assert(!level);
        cover(soft_q && dut.phase==3 && phy_control[0]);
        cover(stopped_q && !phy_control[0]);
        cover(changed_q && !level);
    end
    always_comb if (!started) assume(!rst_n);
    always_comb if (started) begin
        assert(next_limit==(dut.limit_set ? dut.limit : 4));
        if (tracked) assert(dut.have_step && dut.limit==current_limit);
        assert(dut.held[0]==(dut.phase==1 || dut.phase==2 || (dut.phase==3 && level)));
        assert(dut.clear_seen==seen && dut.clear_pending==waiting);
        if (issued) assert(eligible && owed);
        if (waiting || level) assert(!dut.cleared);
        cover(accept && level && clear_done && !interrupted);
        cover(waiting && normal && dut.phase==0 && !level && !interrupted);
        if (check_clear) assert(issued);
        cover(check_clear && running);
        cover(check_clear && dut.phase==0);
        cover(check_clear && dut.have_step && dut.execution==3);
        cover(waiting && in_recovery && !in_l0 && dut.phase==0);
        if (check_stop) begin
            if (over) assert(dut.phase==3 && dut.execution==0 && dut.held==0);
            else assert(running);
        end
        assert(dut.setting==setting);
        if (setting) begin
            assert(remaining!=0);
            assert(18'(remaining)+dut.elapsed==98000);
        end
        if (observe && in_l0 && gen>=4) begin
            cover(next_limit==4 && current_limit==7 && errors==5);
            cover(current_limit==4 && errors==4);
            cover(current_limit==4 && errors==5);
        end
    end
endmodule
