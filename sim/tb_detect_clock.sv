// Base 5.0 4.2.6.1.1 and 4.2.6.2.2. Separate the physical clock
// transition from both the clock manager and the PHY responses.
module tb_detect_clock #(parameter int G=2, F1=62500, WAIT_UP=106250, ACK_UP=0,
    STATUS_UP=14000, WAIT_BACK=0, ACK_BACK=56000, TO_DETECT=0, parameter bit ROOT_PORT=1, ASYNC_DETECT=0);
    timeunit 1ps;
    timeprecision 1ps;
    import pcie_pkg::*;
    localparam int FAST=62500<<(G-1);
    bit clk, rst_n, enter, clock_switched, pclk_change_ok;
    bit enable=1, peer_idle;
    wire [5:0] state;
    wire [3:0] rate, power_down;
    wire [2:0] gen;
    wire [31:0] tx_data;
    wire [3:0] tx_k;
    wire tx_compliance, tx_start_block;
    wire [1:0] tx_header;
    wire clock_request, pclk_change_ack, tx_detect_rx, tx_elec_idle, tx_data_valid;
    int half_ps=500000000/F1;
    int cycles, status_cycles;
    wire [31:0] old_cycles=rate==0 ? WAIT_BACK : WAIT_UP;
    wire [31:0] new_cycles=rate==0 ? ACK_BACK : ACK_UP;
    always begin
        #(half_ps) clk=1; #(half_ps) clk=0;
        if (clock_request && cycles>=old_cycles) half_ps=500000000/(rate==0 ? F1 : FAST);
        clock_switched=clock_request && cycles>=old_cycles+new_cycles;
        cycles=clock_request ? cycles+1 : 0;
    end
    bit [3:0] old_power=2, old_rate;
    wire rate_ack=pclk_change_ack && pclk_change_ok && (rate==0 || status_cycles>=STATUS_UP);
    always @(posedge clk) begin
        old_power<=power_down;
        old_rate<=rate;
        status_cycles<=pclk_change_ack ? status_cycles+1 : 0;
        if (rate!=old_rate) pclk_change_ok<=1;
        else if (rate_ack) pclk_change_ok<=0;
    end
    pcie_phy #(.LANES(1),.PIPE_WIDTH(32),.MAX_GEN(G),.ROOT_PORT(ROOT_PORT),
        .PCLK_GEN1_KHZ(F1),.ASYNC_DETECT(ASYNC_DETECT)) dut(
        .clk,.rst_n,.enable,.presets_ready(1'b1),.target_speed(3'(G)),.retrain(1'b0),.link_disable(1'b0),
        .hot_reset(1'b0),.dl_active(1'b0),.received_dllp(1'b0),.recovery_req(1'b0),.disable_bypass(1'b0),
        .auto_speed_disable(1'b0),.extended_sync(1'b0),.force_eq(1'b0),.select_deemphasis(1'b0),
        .enter_compliance(enter),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'd1),.tx_margin(3'd0),.enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),
        .phy_status(tx_detect_rx || power_down!=old_power || rate_ack),.rx_status(3'b011),
        .rx_valid(1'b0),.rx_data_valid(1'b0),.rx_start_block(1'b0),.rx_elec_idle(peer_idle),
        .rx_data(32'd0),.rx_k(4'd0),.rx_header(2'd0),.clock_request,.clock_switched,
        .pclk_change_ok,.pclk_change_ack,.tx_detect_rx,.tx_elec_idle,.tx_data_valid,.rate,.power_down,
        .tx_data,.tx_k,.tx_compliance,.tx_start_block,.tx_header,
        .eval_done(1'b0),.eval_good(1'b0),.tx_margin_cmd(15'd0),.framing_lane(1'b0),.framing_error(1'b0),
        .data_in(32'd0),.k_in(4'd0),.stream_paused(1'b0),.state,.gen);

    task automatic measure_idle(input logic [5:0] expected_state, input int expected_gen);
        time start, duration;
        do @(posedge clk); while (!(tx_elec_idle && tx_data_valid));
        start=$time;
        do @(posedge clk); while (tx_elec_idle || !tx_data_valid);
        duration=$time-start;
        $display("Gen%0d compliance transition idle %0d ps",gen,duration);
        if (state!==expected_state || gen!==expected_gen || duration<=1ms || duration>2ms)
            $fatal(1,"compliance interval");
        if (expected_gen>=3) begin
            if ({tx_start_block,tx_header,tx_data}!=={1'b1,HDR_OS,32'hffffffff})
                $fatal(1,"wrong first compliance block");
        end else if (tx_k!==7 || (expected_gen==2 ? (tx_compliance!==1 || tx_data!==32'hb5bcbcbc) :
                                                      tx_data[23:0]!=={PAD,PAD,COM}))
            $fatal(1,"wrong first PIPE word %h K=%h",tx_data,tx_k);
    endtask
    time start;
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wait(state==POLL_ACTIVE && !tx_elec_idle && tx_data_valid);
        @(negedge clk); enter=1;
        wait(state==POLL_EIOS);
        measure_idle(POLL_COMPLIANCE,G);
        repeat(16) @(negedge clk);
        if (TO_DETECT!=1) begin
            enter=0;
            wait(state==POLL_DRAIN);
        end
        if (TO_DETECT==0) measure_idle(POLL_ACTIVE,1);
        else begin
            if (TO_DETECT==2) begin
                wait(clock_request && gen==1);
                @(negedge clk);
            end
            peer_idle=1; enable=0;
            wait(state==DET_QUIET);
            start=$time;
            @(negedge clk); enable=1;
            if (ASYNC_DETECT) begin
                // Start a new carrier while the 1 ms Gen1 dwell still applies.
                enter=0;
                wait(gen==1 && dut.rate_ready);
                repeat(8) @(negedge clk);
                if ($time-start>=1ms || power_down!=0 || state!=DET_QUIET)
                    $fatal(1,"missed the Gen1 settling window");
            end else begin
                // Resume peer activity after the P1 command, before PhyStatus.
                wait(power_down==2 && gen==1);
                @(negedge clk);
            end
            peer_idle=0;
            wait(state==DET_ACTIVE);
            $display("Detect.Quiet %0d ps",$time-start);
            if (gen!==1 || $time-start<1ms) $fatal(1,"early Detect");
            if (ASYNC_DETECT) begin
                wait(tx_detect_rx);
                if (power_down!=3 || !tx_elec_idle || peer_idle) $fatal(1,"missing P2 probe");
                wait(state==POLL_ACTIVE && !tx_elec_idle && tx_data_valid);
                if (gen!=1 || power_down!=0) $fatal(1,"bad Polling restart");
            end
        end
        $display("PASS Gen1 PCLK %0d kHz, Gen%0d PCLK %0d kHz, Detect %0d",F1,G,FAST,TO_DETECT);
        $finish;
    end
    initial #4100us $fatal(1,"clock transition timeout in state %0d",state);
endmodule
