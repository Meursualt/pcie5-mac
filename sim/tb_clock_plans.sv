// Enumerate every Original PIPE per-generation clock plan used by
// this controller (PIPE 5.1 Table 3-1). Two lanes acknowledge separately.
module clock_plan #(parameter int PLAN=0, parameter bit ALWAYS_ACK=0) (output bit done);
    timeunit 1ps;
    timeprecision 1ps;
    localparam int W=PLAN<120 ? 8 : PLAN<132 ? 16 : 32;
    localparam int K=PLAN-(W==8 ? 0 : W==16 ? 120 : 132);
    localparam int F1=W==8 ? 250000<<(K%5) : W==16 ? 125000<<(K%3) : K%2 ? 250000 : 62500;
    localparam int F2=W==8 ? 500000<<((K/5)%4) : W==16 ? 250000<<((K/3)%2) : 125000<<((K/2)%2);
    localparam int F3=W==8 ? 1000000<<((K/20)%3) : W==16 ? 500000<<(K/6) : 250000<<(K/4);
    localparam int F4=W==8 ? 2000000<<(K/60) : W==16 ? 1000000 : 500000;
    bit clk, rst_n, clock_switched;
    bit [2:0] target_gen=1;
    bit [3:0] target_power=2;
    bit [1:0] phy_status=3, tx_enable, pclk_change_ok;
    wire [1:0] tx_data_valid, tx_start_block, tx_elec_idle, rx_standby, width, pclk_change_ack;
    wire [3:0] power_down, rate;
    wire [4:0] pclk_rate, timer_pclk;
    wire ready, clock_request, tx_step;
    int frequency=F1;
    pcie_pipe #(.LANES(2),.PIPE_WIDTH(W),.PCLK_GEN1_KHZ(F1),.PCLK_GEN2_KHZ(F2),
        .PCLK_GEN3_KHZ(F3),.PCLK_GEN4_KHZ(F4),.HANDSHAKE_ALL_RATES(ALWAYS_ACK)) dut(
        .*,.detect(1'b0),.rx_status(6'b0),.detect_done(),.detected(),.tx_detect_rx(),.block_start());

    task automatic cycle;
        int half;
        half=500000000/frequency;
        #(half) clk=1; #(half) clk=0;
    endtask
    task automatic change(input int g, next_freq);
        bit handshake;
        handshake=ALWAYS_ACK || frequency!=next_freq;
        target_gen=g; cycle();
        if (rate!==g-1 || (62500<<pclk_rate)!=next_freq || (62500<<timer_pclk)!=frequency ||
            tx_elec_idle!=3 || rx_standby!=3 || ready) $fatal(1,"%m G%0d unsafe rate change",g);
        if (handshake) begin
            pclk_change_ok=1; cycle();
            if (clock_request || |pclk_change_ack || (62500<<timer_pclk)!=frequency)
                $fatal(1,"%m early request or clock");
            pclk_change_ok=3;
            repeat (2+K%4) begin
                cycle();
                if (!clock_request || |pclk_change_ack || (62500<<timer_pclk)!=frequency)
                    $fatal(1,"%m clock changed before external switch");
            end
            frequency=next_freq;
            clock_switched=1; cycle();
            if (clock_request || pclk_change_ack!=3 || (62500<<timer_pclk)!=next_freq || ready)
                $fatal(1,"%m clock ACK or timer handover");
            clock_switched=0;
        end
        phy_status=1; cycle();
        if (ready || (62500<<timer_pclk)!=next_freq) $fatal(1,"%m first lane ACK");
        pclk_change_ok[0]=0; phy_status=2; cycle(); phy_status=0;
        if (handshake) begin
            if (ready || pclk_change_ack!=2) $fatal(1,"%m final PhyStatus");
            pclk_change_ok=0; cycle();
        end
        if (!ready || |rx_standby || |pclk_change_ack) $fatal(1,"%m release");
    endtask

    task automatic stream(input int g);
        int nominal, div, words;
        bit data_expected, first;
        time start;
        nominal=(250000<<(g-1))/(W/8);
        div=frequency/nominal;
        words=0; start=$time;
        tx_enable=3; #1;
        for (int c=0;c<130*div;c++) begin
            data_expected=c%div==0 && (g<=2 || (c/div)%65!=64);
            first=g>=3 && data_expected && words%(128/W)==0;
            if (tx_data_valid!=={2{data_expected}} || tx_step!==data_expected ||
                tx_start_block!=={2{first}} || |tx_elec_idle)
                $fatal(1,"%m G%0d PCLK %0d kHz beat %0d",g,frequency,c);
            if (data_expected) words++;
            cycle();
        end
        if (words!=(g<3 ? 130 : 128) || $time-start-1!=130*(1000000000/nominal))
            $fatal(1,"%m G%0d active words or duration",g);
        tx_enable=0; cycle();
        if (tx_elec_idle!=3) $fatal(1,"%m electrical idle");
    endtask

    initial begin
        cycle(); rst_n=1; phy_status=0; cycle();
        target_power=0; cycle(); phy_status=3; cycle(); phy_status=0;
        if (!ready || power_down!=0 || (8<<width)!=W || (62500<<pclk_rate)!=F1)
            $fatal(1,"%m initial P0");
        stream(1);
        change(2,F2); stream(2);
        change(3,F3); stream(3);
        change(4,F4); stream(4);
        change(5,32000000/W); stream(5);
        change(1,F1);
        done=1;
    end
endmodule

module tb_clock_plans;
    timeunit 1ps;
    timeprecision 1ps;
    wire [279:0] done;
    for (genvar i=0;i<280;i++) begin
        clock_plan #(.PLAN(i%140),.ALWAYS_ACK(i>=140)) sweep(done[i]);
    end
    initial begin
        wait(&done);
        $display("PASS PIPE: 140 clock plans x 2 handshake policies, Gen1 to Gen5 and back, timed data beats");
        $finish;
    end
endmodule
