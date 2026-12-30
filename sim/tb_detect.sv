// Exercise the partial receiver-detection branch for a 62.5 MHz PHY.
// Keep the normative 12 ms delay, including the second measurement.
module tb_detect #(parameter int HALF_FS=8000000);
    timeunit 1fs;
    timeprecision 1fs;
    import pcie_pkg::*;
    localparam int N=4;
    bit clk, rst_n, detect_done;
    logic [3:0] detected;
    wire [5:0] state;
    wire detect;
    wire [3:0] tx_enable, active;
    wire [4:0] link_width;
    bit idle;
    always #HALF_FS clk=!clk;
    pcie_ltssm #(.LANES(N),.ROOT_PORT(1)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed(3'd5),.retrain(1'b0),.link_disable(1'b0),
        .disable_bypass(1'b0),.auto_speed_disable(1'b0),.extended_sync(1'b0),.force_eq(1'b0),
        .select_deemphasis(1'b0),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'd0),.tx_margin(3'd0),.loop_end(4'd0),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),
        .hot_reset(1'b0),.dl_active(1'b0),.recovery_req(1'b0),.clock_request(1'b0),.target_pclk(5'd0),
        .pclk_rate(5'd0),.gen(3'd1),
        .at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready(1'b1),.detect_done,.detected,.rx_elec_idle({N{idle}}),.rx_valid(4'h0),
        .os_valid(4'b0),.disable_pair(4'b0),.inverted(4'b0),.ts2(4'b0),.link_pad(4'b0),.lane_pad(4'b0),
        .os_tail(16'b0),.os_kind(16'b0),.run(16'b0),.idles(4'b0),.last_ts(320'b0),.set_start(1'b0),.finished(1'b0),
        .stream_paused(1'b0),.packet_start(1'b0),.sent(4'b0),.eq_accepted(4'b0),.state,.detect,.tx_enable,
        .received_dllp(1'b0),.setting_error(4'd0),.active,.link_width);

    time entered;
    task automatic wait_12ms;
        wait (detect);
        if ($time-entered<12ms || $time-entered>18ms)
            $fatal(1,"Detect wait %0d fs",$time-entered);
        $display("Detect state %0d after %0d fs",state,$time-entered);
    endtask
    task automatic measure(input logic [3:0] mask);
        wait (detect);
        @(negedge clk);
        idle=mask==0;
        detected=mask;
        detect_done=1;
        @(posedge clk); entered=$time;
        @(negedge clk);
        detect_done=0;
    endtask
    task automatic partial(input logic [3:0] a, b);
        measure(a);
        if (state!=DET_WAIT || |tx_enable) $fatal(1,"partial detection skipped wait");
        wait_12ms();
        measure(b);
    endtask
    initial begin
        repeat (2) @(negedge clk);
        rst_n=1;
        measure(0);
        if (state!=DET_QUIET) $fatal(1,"no receivers");
        wait_12ms();
        partial(4'b0011,4'b0001);
        if (state!=DET_QUIET) $fatal(1,"unstable result");
        partial(4'b0011,4'b0011);
        if (state!=POLL_ACTIVE || tx_enable!=3 || link_width!=2) $fatal(1,"x2 detect");
        $display("PASS Detect: none, changing receiver mask, stable x2 on x4 port and 12 ms wait");
        $finish;
    end
    initial #55ms $fatal(1,"Detect timeout");
endmodule
