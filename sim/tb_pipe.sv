module pipe_scenario #(
    parameter int N = 1, W = 8, F = 62500
) (
    input logic clk,
    output logic done
);
    logic rst_n, detect;
    logic [2:0] target_gen;
    logic [3:0] target_power;
    logic [N-1:0] tx_enable, phy_status;
    bit [N-1:0] pclk_change_ok;
    bit clock_switched;
    wire [N-1:0] pclk_change_ack;
    wire clock_request;
    logic [4:0] prior_clk;
    logic [3*N-1:0] rx_status;
    wire [N-1:0] tx_elec_idle, rx_standby, tx_detect_rx, tx_start_block, tx_data_valid, detected;
    wire [3:0] rate, power_down;
    wire [1:0] width;
    wire [4:0] pclk_rate, timer_pclk;
    wire ready, detect_done, tx_step, block_start;
    pcie_pipe #(.LANES(N),.PIPE_WIDTH(W),.PCLK_MIN_KHZ(F)) dut (.*);

    task automatic respond(input logic detection);
        if (pclk_rate!=prior_clk) begin
            for (int i=0;i<N;i++) begin
                pclk_change_ok[i]=1;
                @(negedge clk);
                if (clock_request!==(i==N-1) || |pclk_change_ack)
                    $fatal(1,"%m early PLL request");
            end
            clock_switched=1;
            @(negedge clk);
            clock_switched=0;
            if (!(&pclk_change_ack)) $fatal(1,"%m missing clock ACK");
        end
        for (int i=N-1; i>=0; i--) begin
            if (ready || tx_elec_idle !== {N{1'b1}} || tx_step)
                $fatal(1, "%m started early");
            if (detection && (tx_detect_rx !== '1 || power_down!=2 || detect_done))
                $fatal(1, "%m detect handshake");
            phy_status = 1 << i;
            rx_status = 0;
            rx_status[i*3+:3] = i%2 == 0 ? 3'b011 : 3'b000;
            @(negedge clk);
        end
        phy_status = 0;
        if (pclk_rate!=prior_clk) begin
            if (ready) $fatal(1,"%m proceeded before PclkChangeOk fell");
            pclk_change_ok=0;
            @(negedge clk);
            if (|pclk_change_ack) $fatal(1,"%m sticky clock ACK");
            prior_clk=pclk_rate;
        end
    endtask

    task automatic stream(input int gen, input int clocks);
        int freq, divisor, phase, beats;
        freq = (250000 << (gen-1)) / (W/8);
        divisor = 1;
        while (freq * divisor < F) divisor *= 2;
        if (W==32 && gen==1 && divisor==2) divisor = 4;
        if (62500 << pclk_rate != freq * divisor || rate != gen-1 || 8<<width != W)
            $fatal(1, "%m wrong rate %d or PCLK %d", rate,pclk_rate);
        beats = 0;
        tx_enable = '1;
        for (int t=0; t<clocks; t++) begin
            #1;
            phase = (t / divisor) % 65;
            if (tx_step !== (t % divisor == 0 && (gen < 3 || phase != 64)) ||
                tx_data_valid !== {N{tx_step}} || tx_elec_idle !== 0)
                $fatal(1, "%m Gen%0d at %0d invalid strobe", gen, t);
            if (block_start !== (tx_step && (beats % (128/W) == 0)) ||
                tx_start_block !== {N{gen>=3 && block_start}})
                $fatal(1, "%m incorrect block start");
            beats += tx_step;
            @(negedge clk);
        end
        tx_enable = 0;
        #1;
        while (!(&tx_elec_idle)) @(negedge clk);
        @(negedge clk);
    endtask

    task automatic join_and_idle;
        tx_enable = 1;
        repeat (2) @(negedge clk);
        tx_enable = '1;
        for (int i=2; i<=64; i++) begin
            #1;
            if (tx_elec_idle !== ~N'(1)) $fatal(1,"%m late lane joined early");
            @(negedge clk);
        end
        #1;
        if (!(&tx_start_block) || |tx_elec_idle) $fatal(1,"%m late lane not aligned");
        repeat (64) @(negedge clk);
        target_power=1;
        #1;
        if (|tx_elec_idle || |tx_data_valid || |rx_standby)
            $fatal(1,"%m transition in invalid slot");
        @(negedge clk);
        if (!(&tx_elec_idle) || !(&tx_data_valid) || |rx_standby || power_down!=0)
            $fatal(1,"%m bad P0s entry");
        @(negedge clk);
        if (power_down!=1 || |rx_standby) $fatal(1,"%m P0s");
        respond(0);
        tx_enable=0; target_power=0;
        @(negedge clk);
        respond(0);
    endtask

    initial begin
        done=0; rst_n=0; phy_status='1; rx_status=0; target_gen=1;
        target_power=2; detect=0; tx_enable=0;
        repeat (2) @(negedge clk);
        rst_n=1; detect=1;
        // Request detection while the lanes leave reset at different times.
        repeat (N) begin
            @(negedge clk);
            if (ready || rate!=0 || power_down!=2 || tx_detect_rx!=0 || !(&tx_elec_idle))
                $fatal(1,"%m reset");
            phy_status=phy_status>>1;
        end
        @(negedge clk);
        if (!ready) $fatal(1,"%m reset completion");
        prior_clk=pclk_rate;
        @(negedge clk);
        detect=0; target_power=0; // P0 must wait for the last lane.
        respond(1);
        if (!detect_done || tx_detect_rx!=0 || power_down!=2) $fatal(1,"%m detect done");
        for (int i=0; i<N; i++)
            if (detected[i] !== (i%2==0)) $fatal(1,"%m wrong receiver mask");
        repeat (2) @(negedge clk);
        if (power_down!=0) $fatal(1,"%m missing queued P0");
        respond(0);
        for (int gen=1; gen<=5; gen++) begin
            if (gen>1) begin
                target_gen=gen;
                #1;
                if (!(&rx_standby) || !(&tx_elec_idle)) $fatal(1,"%m change guard");
                @(negedge clk);
                respond(0);
            end
            if (!ready || rx_standby!=0 || power_down!=0) $fatal(1,"%m P0");
            stream(gen,23);
            stream(gen,145*(F > 250000 ? F/250000 : 1)*W/8);
        end
        join_and_idle();
        target_gen=1; target_power=2;
        @(negedge clk);
        if (power_down!=0 || rate!=0) $fatal(1,"%m rate before power");
        respond(0);
        @(negedge clk);
        respond(0);
        if (!ready || power_down!=2) $fatal(1,"%m P1");
        // Exercise transitions with no rate change: each lane must
        // acknowledge P0 before proceeding to the other sleep state.
        for (int i=0;i<2;i++) begin
            target_power=i ? 2 : 3;
            @(negedge clk);
            if (power_down!=0 || rate!=0) $fatal(1,"%m missing P0 bridge");
            respond(0);
            if (ready) $fatal(1,"%m partial power transition");
            @(negedge clk);
            if (power_down!=target_power) $fatal(1,"%m wrong low-power command");
            respond(0);
            if (!ready) $fatal(1,"%m missing final acknowledgement");
        end
        done=1;
    end
endmodule

module tb_pipe;
    bit clk;
    always #5 clk = !clk;
    wire [17:0] done;
    for (genvar i=0; i<5; i++)
        for (genvar j=0; j<3; j++)
            pipe_scenario #(1<<i,8<<j) test(clk,done[3*i+j]);
    pipe_scenario #(1,8,4000000) x8(clk,done[15]);
    pipe_scenario #(2,16,500000) x16(clk,done[16]);
    pipe_scenario #(4,32,125000) x32(clk,done[17]);
    initial begin
        wait (&done);
        $display("PASS PIPE: x1/x2/x4/x8/x16, Gen1-5, 8/16/32 bits, strobes, rate and P2 handshakes");
        $finish;
    end
    initial #200000 $fatal(1,"PIPE timeout");
endmodule
