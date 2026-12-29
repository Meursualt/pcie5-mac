// PIPE 5.1 8.3, 8.6.1 and 8.9. The PHY holds each asynchronous P2
// result independently until the MAC drops the shared TxDetectRx.
module tb_pipe_async_detect;
    timeunit 1ps;
    timeprecision 1ps;
    bit clk, rst_n, detect, clock_switched;
    bit [2:0] target_gen=1;
    bit [3:0] target_power=2;
    bit [1:0] phy_status, pclk_change_ok;
    bit [5:0] rx_status;
    wire [1:0] tx_detect_rx, detected, tx_elec_idle, pclk_change_ack;
    wire [3:0] rate, power_down;
    wire [4:0] pclk_rate, timer_pclk;
    wire ready, detect_done, clock_request;

    pcie_pipe #(.LANES(2),.PCLK_GEN1_KHZ(250000),.HANDSHAKE_ALL_RATES(1)) dut(
        .clk,.rst_n,.target_gen,.target_power,.detect,.tx_enable(2'b00),
        .phy_status,.rx_status,.pclk_change_ok,.clock_switched,.clock_request,
        .pclk_change_ack,.ready,.detect_done,.detected,.rate,.power_down,
        .pclk_rate,.timer_pclk,.tx_detect_rx,.tx_elec_idle);

    int half_ps=2000;
    always begin
        #(half_ps); clk=1;
        if (clock_switched) half_ps=8000>>pclk_rate;
        #(half_ps); clk=0;
    end

    // Inject the last power-entry pulse immediately before a pending probe.
    task automatic power(input int expected);
        @(negedge clk);
        if (power_down!==expected || |tx_detect_rx || ready) $fatal(1,"power %0d",expected);
        phy_status=2;
        @(negedge clk);
        if (|tx_detect_rx || ready) $fatal(1,"missing power response");
        phy_status=1;
        @(negedge clk); phy_status=0;
    endtask

    task automatic change_rate(input int code);
        @(negedge clk);
        if (power_down!=0 || pclk_rate!=code || rate+1!=target_gen || |tx_detect_rx)
            $fatal(1,"rate change outside P0");
        pclk_change_ok=3;
        @(negedge clk);
        if (!clock_request) $fatal(1,"missing PCLK request");
        clock_switched=1;
        @(negedge clk); clock_switched=0;
        if (pclk_change_ack!==3 || timer_pclk!=code) $fatal(1,"PCLK handover");
        phy_status=3;
        @(negedge clk); phy_status=0; pclk_change_ok=0;
        @(negedge clk);
    endtask

    task automatic check_busy(input bit asserted);
        @(negedge clk);
        if (tx_detect_rx!=={2{asserted}} || power_down!=3 || rate!=0 ||
            tx_elec_idle!==3 || ready || detect_done)
            $fatal(1,"P2 handshake TxDetectRx=%b PhyStatus=%b",tx_detect_rx,phy_status);
    endtask

    task automatic probe(input bit first, input bit [1:0] found);
        // Hold stale RxStatus through the entry pulses. New results change
        // only as their lane completes, away from the PCLK edges.
        rx_status='1;
        repeat(4) check_busy(1);
        #311; rx_status[3*first+:3]=found[first] ? 3 : 0;
        phy_status[first]=1;
        repeat(5) check_busy(1);
        #2431; rx_status[3*!first+:3]=found[!first] ? 3 : 0;
        phy_status[!first]=1;
        // The second lane responded just after the rising edge.
        repeat(3) check_busy(1);
        check_busy(0);
        #729; phy_status[!first]=0; rx_status[3*!first+:3]='1;
        repeat(5) check_busy(0);
        #333; phy_status[first]=0; rx_status='1;
        repeat(2) check_busy(0);
        @(negedge clk);
        if (!detect_done || detected!==found || |tx_detect_rx || ready)
            $fatal(1,"P2 result %b expected %b",detected,found);
        detect=0;
        @(negedge clk);
        if (detect_done || !ready) $fatal(1,"P2 report width");
    endtask

    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        @(negedge clk);
        target_power=0; power(0);
        target_power=3; detect=1; power(3);
        probe(1,2'b01);
        detect=1; probe(0,2'b10);

        // Ask for detection at Gen5 in P2. Only Gen1 may start it.
        target_gen=5; detect=1;
        power(0); change_rate(4); power(3);
        repeat(4) begin
            @(negedge clk);
            if (!ready || |tx_detect_rx || detect_done) $fatal(1,"Gen5 detection");
        end
        target_gen=1;
        power(0); change_rate(2); power(3);
        probe(0,2'b11);
        target_power=0; power(0);
        @(negedge clk);
        if (!ready || |tx_detect_rx || detect_done) $fatal(1,"P0 after detection");
        $display("PASS P2 Gen1 repeat, Gen5 return, staggered x2 assertion and release, P0");
        $finish;
    end
    initial #2us $fatal(1,"P2 detection timeout");
endmodule
