// PIPE 5.1 Table 3-1 and sections 8.3, 8.6, 8.9 and 8.26.
// Independently predict the command, response, clock and data pins.
module proof_pipe (
    input logic clk, rst_n, detect, clock_switched,
    input logic [2:0] target_gen,
    input logic [3:0] target_power,
    input logic [15:0] tx_enable, phy_status, pclk_change_ok,
    input logic [47:0] rx_status
);
    logic started=0;
    always_ff @(posedge clk) started<=1;
    always_comb begin
        if (!started) assume(!rst_n);
        assume(target_gen>=1 && target_gen<=5 && target_power<=3);
    end

    for (genvar i=0;i<3;i++) begin : profile
        // 8 bits at a fixed 4 GHz. 16 bits with mandatory handshake
        // even at a fixed rate. 32 bits at native PCLKs.
        localparam int W=8<<i, F=i==0 ? 4000000 : i==1 ? 250000 : 62500;
        wire ready, detect_done, clock_request, tx_step, block_start;
        wire [15:0] detected, tx_detect_rx, tx_elec_idle, rx_standby;
        wire [15:0] pclk_change_ack, tx_start_block, tx_data_valid;
        wire [1:0] width;
        wire [3:0] rate, power_down;
        wire [4:0] pclk_rate, timer_pclk;
        pcie_pipe #(.LANES(16),.PIPE_WIDTH(W),.PCLK_MIN_KHZ(F),
                    .HANDSHAKE_ALL_RATES(i==1)) dut(.*);

        logic [3:0] speed, power;
        logic [4:0] applied;
        logic [15:0] pending, result, ack, previous;
        logic startup, shifting, moving, probing, report, switched;
        wire [4:0] frequency=i==0 ? 6 : i==1 ? (speed==0 ? 2 : speed+1) : speed;
        wire change=speed+1!=target_gen;
        wire free_bus=!(startup || moving || shifting || probing || report);
        wire available=free_bus && !change && power==target_power;

        // Position in PCLKs within a full 64-beat group. Fast PCLKs
        // add empty cycles and Gen3+ adds one sync-header slot.
        logic [10:0] position;
        wire [2:0] shift=i==0 ? 3'(4-speed) : 3'(i==1 && speed==0);
        wire [10:0] group_size=(speed<2 ? 11'd64 : 11'd65)<<shift;
        wire [6:0] word_index=7'(position>>shift);
        wire data_cycle=word_index<64 && (position & ((11'd1<<shift)-1'b1))==0;
        wire [15:0] eligible=(speed<2 || position==0) ? tx_enable : tx_enable & previous;
        wire [15:0] sending=data_cycle ? (available && power==0 ? eligible : 16'b0) : previous;
        wire step=data_cycle && |sending;
        wire start=step && word_index%(128/W)==0;
        wire adjust=free_bus && !available && data_cycle;
        wire set_rate=adjust && change && (power==0 || power==2);
        wire set_power=adjust && !set_rate;
        wire probe=available && power==2 && detect;

        wire handshake=shifting && i!=0;
        wire request=handshake && !switched && &pclk_change_ok;
        wire commit=request && clock_switched;
        wire [15:0] response=phy_status & (handshake ? ack : 16'hffff);
        wire [15:0] remaining=pending & ~response;
        wire finished=!(|remaining) && !(|pclk_change_ok);

        always_ff @(posedge clk) begin
            if (!rst_n) begin
                startup<=1; shifting<=0; moving<=0; probing<=0; report<=0;
                speed<=0; power<=2; applied<=i==0 ? 6 : i==1 ? 2 : 0;
                switched<=0; ack<=0; pending<=0; result<=0;
                position<=0; previous<=0;
            end else begin
                startup<=startup && |phy_status;
                shifting<=set_rate || (shifting && !finished);
                moving<=set_power || (moving && !finished);
                probing<=probe || (probing && !finished);
                report<=probing && finished;
                if (set_rate) speed<=4'(target_gen)-1'b1;
                if (set_power) power<=power==0 ? target_power : 0;
                pending<=adjust || probe ? '1 : remaining;
                for (int j=0;j<16;j++)
                    if (probing && pending[j] && phy_status[j]) result[j]<=rx_status[3*j+:3]==3;
                if (commit) applied<=frequency;
                switched<=commit || (switched && !finished);
                ack<=commit ? '1 : ack & pclk_change_ok;
                previous<=sending;
                position<=!(|sending) || position+1'b1==group_size ? 0 : position+1'b1;
            end
        end

        always_comb if (started && rst_n) begin
            assert(width==i && rate==speed && power_down==power);
            assert(pclk_rate==frequency && timer_pclk==applied);
            assert(ready==available && clock_request==request && pclk_change_ack==ack);
            assert(tx_detect_rx==(probing ? pending : 16'b0));
            assert(detected==result && detect_done==report);
            assert(rx_standby=={16{power==0 && (shifting || set_rate)}});
            assert(tx_elec_idle==~sending && tx_data_valid=={16{data_cycle}});
            assert(tx_step==step && block_start==start);
            assert(tx_start_block==((start && speed>=2) ? sending : 16'b0));

            // Strengthen induction by relating the external model to
            // the occupied operation, outstanding lanes and data phase.
            assert(speed<=4 && power<=3 && $onehot0({startup,shifting,moving,probing,report}));
            assert(dut.state==(startup ? 0 : shifting ? 2 : moving ? 3 : probing ? 4 : report ? 5 : 1));
            assert(dut.pending==pending && dut.active_q==previous);
            if (free_bus || startup || report) assert(!(|pending));
            if (!free_bus || power!=0) assert(!(|previous) && position==0);
            if (!handshake) assert(!switched);
            if (!handshake || switched) assert(applied==frequency);
            if (probing || report) assert(power==2);
            if (shifting) assert(dut.clock_done==switched && dut.switch_needed==handshake);
            if (!switched) assert(!(|ack));
            if (handshake && !switched) assert(&pending);
            assert(position<group_size && dut.beat<=(speed>=2 ? 64 : 63));
            assert(dut.delay_count<(11'd1<<shift));
            assert(position==((dut.beat==0 && dut.delay_count!=0 ? group_size :
                              11'(dut.beat)<<shift)-dut.delay_count));

            cover(power==3 && set_power);
            cover(report && result==16'h5555);
            cover(probing && |pending && !(&pending));
            if (i!=0) cover(|ack && !(&ack) && |pending);
            cover(step && speed==4);
            if (i==2) cover(start && speed==4 && |previous && |(sending & ~previous));
        end
    end
endmodule
