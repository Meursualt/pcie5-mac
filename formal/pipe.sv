// PIPE 5.1 Table 3-1 and sections 8.3, 8.6, 8.9 and 8.26.
// Independently predict the command, response, clock and data pins.
module proof_pipe #(
    parameter int LANES=16, FIRST=-1, COUNT=3
) (
    input logic clk, rst_n, detect, clock_switched,
    input logic [2:0] target_gen,
    input logic [3:0] target_power,
    input logic [LANES-1:0] tx_enable, phy_status, pclk_change_ok,
    input logic [3*LANES-1:0] rx_status
);
    logic started=0;
    always_ff @(posedge clk) started<=1;
    always_comb begin
        if (!started) assume(!rst_n);
        assume(target_gen>=1 && target_gen<=5 && target_power<=3);
    end

    // Profiles 0..139 switch on a PCLK change, 140..279 always
    // handshake. The default checks automatic selection at three floors.
    for (genvar k=0;k<COUNT;k++) begin : profile
        localparam bit AUTO=FIRST<0;
        localparam int P=AUTO ? (k==0 ? 119 : k==1 ? 121 : 132) : (FIRST+k)%140;
        localparam bit ALWAYS=AUTO ? k==1 : FIRST+k>=140;
        localparam int i=P<120 ? 0 : P<132 ? 1 : 2;
        localparam int W=8<<i, J=P-(i==0 ? 0 : i==1 ? 120 : 132);
        // PCLK code is the exponent relative to 62.5 MHz. Enumerate
        // the Table 3-1 choices independently of the DUT's bit masks.
        localparam int C1=i==0 ? 2+J%5 : i==1 ? 1+J%3 : 2*(J%2);
        localparam int C2=i==0 ? 3+(J/5)%4 : i==1 ? 2+(J/3)%2 : 1+(J/2)%2;
        localparam int C3=i==0 ? 4+(J/20)%3 : i==1 ? 3+J/6 : 2+J/4;
        localparam int C4=i==0 ? 5+J/60 : 5-i;
        localparam int C5=6-i;
        wire ready, detect_done, clock_request, tx_step, block_start;
        wire [LANES-1:0] detected, tx_detect_rx, tx_elec_idle, rx_standby;
        wire [LANES-1:0] pclk_change_ack, tx_start_block, tx_data_valid;
        wire [1:0] width;
        wire [3:0] rate, power_down;
        wire [4:0] pclk_rate, timer_pclk;
        pcie_pipe #(.LANES(LANES),.PIPE_WIDTH(W),
            .PCLK_MIN_KHZ(AUTO ? 62500<<C1 : 62500),
            .PCLK_GEN1_KHZ(AUTO ? 0 : 62500<<C1),.PCLK_GEN2_KHZ(AUTO ? 0 : 62500<<C2),
            .PCLK_GEN3_KHZ(AUTO ? 0 : 62500<<C3),.PCLK_GEN4_KHZ(AUTO ? 0 : 62500<<C4),
            .HANDSHAKE_ALL_RATES(ALWAYS)) dut(.*);

        logic [3:0] speed, power;
        logic [4:0] applied;
        logic [LANES-1:0] pending, result, ack, previous;
        logic startup, shifting, moving, probing, draining, report, switched;
        logic [LANES-1:0] sample, delayed;
        wire async_probe=probing && power==3;
        wire [4:0] frequency=speed==0 ? C1 : speed==1 ? C2 : speed==2 ? C3 : speed==3 ? C4 : C5;
        wire change=speed+1!=target_gen;
        wire free_bus=!(startup || moving || shifting || probing || draining || report);
        wire available=free_bus && !change && power==target_power;

        // Position in PCLKs within a full 64-beat group. Fast PCLKs
        // add empty cycles and Gen3+ adds one sync-header slot.
        logic [10:0] position;
        wire [2:0] shift=3'(frequency+i-2-speed);
        wire [10:0] group_size=(speed<2 ? 11'd64 : 11'd65)<<shift;
        wire [6:0] word_index=7'(position>>shift);
        wire data_cycle=word_index<64 && (position & ((11'd1<<shift)-1'b1))==0;
        wire [LANES-1:0] eligible=(speed<2 || position==0) ? tx_enable : tx_enable & previous;
        wire [LANES-1:0] sending=data_cycle ? (available && power==0 ? eligible : '0) : previous;
        wire step=data_cycle && |sending;
        wire start=step && word_index%(128/W)==0;
        wire adjust=free_bus && !available && data_cycle;
        wire set_rate=adjust && change && (power==0 || power==2);
        wire set_power=adjust && !set_rate;
        wire probe=available && detect && target_gen==1 && (power==2 || power==3);

        wire handshake=shifting && (ALWAYS || switched || frequency!=applied);
        wire request=handshake && !switched && &pclk_change_ok;
        wire commit=request && clock_switched;
        wire [LANES-1:0] response=async_probe ? delayed : phy_status & (handshake ? ack : '1);
        wire [LANES-1:0] remaining=pending & ~response;
        wire finished=!(|remaining) && !(|pclk_change_ok);

        always_ff @(posedge clk) begin
            if (!rst_n) begin
                startup<=1; shifting<=0; moving<=0; probing<=0; draining<=0; report<=0;
                speed<=0; power<=2; applied<=C1;
                switched<=0; ack<=0; pending<=0; result<=0;
                position<=0; previous<=0; sample<=0; delayed<=0;
            end else begin
                startup<=startup && |phy_status;
                shifting<=set_rate || (shifting && !finished);
                moving<=set_power || (moving && !finished);
                probing<=probe || (probing && !finished);
                // Discard samples outside the P2 command and release.
                // P1 still reports immediately after the final lane pulse.
                sample<=async_probe || draining ? phy_status : '0;
                delayed<=async_probe || draining ? sample : '0;
                draining<=(async_probe && finished) || (draining && |delayed);
                report<=(probing && power==2 && finished) || (draining && !(|delayed));
                if (set_rate) speed<=4'(target_gen)-1'b1;
                if (set_power) power<=power==0 ? target_power : 0;
                pending<=adjust || probe ? '1 : remaining;
                for (int j=0;j<LANES;j++)
                    if (probing && pending[j] && response[j]) result[j]<=rx_status[3*j+:3]==3;
                if (commit) applied<=frequency;
                switched<=commit || (switched && !finished);
                ack<=commit ? '1 : ack & pclk_change_ok;
                previous<=sending;
                position<=!(|sending) || position+1'b1==group_size ? 0 : position+1'b1;
            end
        end

        always_comb if (!rst_n) assert(!tx_detect_rx && !detect_done);
        always_comb if (started && rst_n) begin
            assert(width==i && rate==speed && power_down==power);
            assert(pclk_rate==frequency && timer_pclk==applied);
            assert(ready==available && clock_request==request && pclk_change_ack==ack);
            assert(tx_detect_rx=={LANES{probing}});
            assert(detected==result && detect_done==report);
            assert(rx_standby=={LANES{power==0 && (shifting || set_rate)}});
            assert(tx_elec_idle==~sending && tx_data_valid=={LANES{data_cycle}});
            assert(tx_step==step && block_start==start);
            assert(tx_start_block==((start && speed>=2) ? sending : '0));

            // Strengthen induction by relating the external model to
            // the occupied operation, outstanding lanes and data phase.
            assert(speed<=4 && power<=3 && $onehot0({startup,shifting,moving,probing,draining,report}));
            assert(dut.state==(startup ? 0 : shifting ? 2 : moving ? 3 : probing ? 4 : report ? 5 : draining ? 6 : 1));
            assert(dut.pending==pending && dut.active_q==previous);
            assert(dut.detect_meta==sample && dut.detect_sync==delayed);
            if (free_bus || startup || draining || report) assert(!(|pending));
            if (!free_bus || power!=0) assert(!(|previous) && position==0);
            if (!handshake) assert(!switched);
            if (!handshake || switched) assert(applied==frequency);
            if (probing || report) assert(speed==0 && (power==2 || power==3));
            if (draining) assert(power==3 && speed==0 && !ready && !detect_done && !tx_detect_rx);
            if (shifting) assert(dut.clock_done==switched && dut.switch_needed==handshake);
            if (!switched) assert(!(|ack));
            if (handshake && !switched) assert(&pending);
            assert(position<group_size && dut.beat<=(speed>=2 ? 64 : 63));
            assert(dut.delay_count<(11'd1<<shift));
            assert(position==((dut.beat==0 && dut.delay_count!=0 ? group_size :
                              11'(dut.beat)<<shift)-dut.delay_count));

            cover(power==3 && set_power);
            cover(report && power==2);
            cover(available && detect && speed==4 && power==2 && !tx_detect_rx);
            cover(available && detect && speed==4 && power==3 && !tx_detect_rx);
            cover(report && result==LANES'(16'h5555));
            cover(step && speed==4);
            if (LANES>1) begin
                cover(probing && |pending && !(&pending));
                if (ALWAYS || C1!=C5 || C2!=C5 || C3!=C5 || C4!=C5) cover(|ack && !(&ack) && |pending);
                if (i==2) cover(start && speed==4 && |previous && |(sending & ~previous));
            end
        end

        // Require one complete x2 transaction with staggered assertion
        // and release. This witness adds no assumptions to the proof.
        if (LANES==2) begin : held_status
            logic slow, valid, queued, withdrawn;
            always_ff @(posedge clk) begin
                if (!rst_n || probe) begin
                    slow<=0; valid<=1;
                end else if (async_probe) begin
                    if (|(sample & ~phy_status) || (phy_status[0] && rx_status[2:0]!=3) ||
                        (phy_status[1] && rx_status[5:3]!=0)) valid<=0;
                end else if (draining) begin
                    if (|(phy_status & ~sample)) valid<=0;
                    if (delayed==2'b10) slow<=1;
                end
                // The caller withdraws Detect before the last lane answers,
                // then requests P0 during release and holds it to completion.
                if (!rst_n || detect) withdrawn<=0;
                else if (async_probe && pending==2'b10 && !phy_status[1]) withdrawn<=1;
                if (!rst_n || target_power!=0 || target_gen!=1) queued<=0;
                else if (draining && |delayed && $past(target_power)==3) queued<=1;
            end
            always_comb if (started && valid) begin
                // The synchronous reference retains the interrupted phase
                // on the edge where reset already suppresses the DUT pins.
                cover(!rst_n && async_probe && sample==2'b01 && !delayed);
                cover(!rst_n && draining && delayed==2'b11 && |sample);
                cover(rst_n && withdrawn && !detect && power==3 && detect_done && detected==2'b01);
                cover(rst_n && withdrawn && !detect && slow && queued &&
                      ready && power_down==0 && rate==0 && detected==2'b01);
            end
        end
    end
endmodule
