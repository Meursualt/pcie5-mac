// A synchronous Original PIPE test PHY for one direction. Receive lanes
// may be reversed. Odd lanes have one extra clock of propagation delay.
module pipe_channel #(
    parameter int N=1, W=32,
    parameter bit REVERSE=0, HANDSHAKE_ALL_RATES=0,
    parameter int EXTRA_DELAY=0
) (
    input logic clk, rst_n, wake,
    input logic [N-1:0] present,
    input logic [3:0] local_rate, local_power, remote_rate, remote_power,
    input logic [N-1:0] detect, tx_idle, tx_valid, tx_start, eval_req,
    input logic [N-1:0] pclk_change_ack,
    input logic [4:0] pclk_rate,
    output logic [N-1:0] pclk_change_ok,
    input logic [N*W-1:0] tx_data,
    input logic [N*W/8-1:0] tx_k,
    input logic [N*2-1:0] tx_header,
    output logic [N-1:0] phy_status, rx_valid, rx_data_valid, rx_start, rx_idle, eval_done,
    output logic [N*3-1:0] rx_status,
    output logic [N*W-1:0] rx_data,
    output logic [N*W/8-1:0] rx_k,
    output logic [N*2-1:0] rx_header
);
    localparam int B=W/8;
    logic [3:0] rate_q, power_q;
    logic [4:0] pclk_q;
    logic [N-1:0] detect_q;
    always @(posedge clk) begin
        rate_q<=local_rate; power_q<=local_power; detect_q<=detect; pclk_q<=pclk_rate;
        eval_done<=eval_req;
    end
    wire handshake=pclk_q!=pclk_rate || (HANDSHAKE_ALL_RATES && local_rate!=rate_q);
    wire changing=(local_rate!=rate_q && !handshake) || local_power!=power_q;
    for (genvar i=0;i<N;i++) begin : route
        localparam int J=REVERSE ? N-1-i : i;
        // Add the same flight time to every lane in P0. The PHY's
        // status handshake and low-power carrier detector remain local.
        localparam int LAST=EXTRA_DELAY+(i%2);
        logic [W+B+5:0] flight[0:LAST];
        wire rx_active;
        logic response, found;
        // Electrical activity is visible before the receiver can decode
        // the peer's rate. Preserve per-lane flight time in P0.
        wire active=present[i] && (remote_power==0 || remote_power==3) && !tx_idle[J];
        wire on=active && local_power==0 && remote_power==0 && local_rate==remote_rate;
        wire detecting=detect[i] && (local_power==2 || local_power==3);
        wire reply=changing || (detecting && (local_power==3 || !detect_q[i]));
        always @(posedge clk) begin
            if (!rst_n || (phy_status[i] && pclk_change_ack[i])) pclk_change_ok[i]<=0;
            else if (handshake) pclk_change_ok[i]<=1;
            flight[0]<={active,on,tx_valid[J],tx_start[J],tx_header[J*2+:2],tx_k[J*B+:B],tx_data[J*W+:W]};
            for (int j=1;j<=LAST;j++) flight[j]<=flight[j-1];
            response<=reply;
            found<=detecting && present[i];
            phy_status[i]<=!rst_n || (pclk_change_ok[i] && pclk_change_ack[i] && !phy_status[i]) ||
                           (i%2 ? response : reply);
            rx_status[3*i+:3]<= (i%2 ? found : detecting && present[i]) ? 3'b011 : 3'b000;
        end
        assign {rx_active,rx_valid[i],rx_data_valid[i],rx_start[i],rx_header[2*i+:2],
            rx_k[i*B+:B],rx_data[i*W+:W]}=flight[LAST];
        assign rx_idle[i]=!wake && !(local_power==0 ? rx_active : active);
    end
endmodule

// Switch each port on an edge shared by the old and new PCLK.
// Both dividers start in phase and follow their own PHY handshake.
module pipe_test_clock (
    input logic rst_n, clock_request,
    input logic [4:0] pclk_rate, timer_pclk,
    output bit pclk, clock_switched
);
    timeunit 1ps;
    timeprecision 1ps;
    int half_ps, phase_ps=0;
    bit [4:0] applied;
    initial begin
        #8ns; pclk=1;
        forever begin
            #1ps;
            if (!rst_n) applied=timer_pclk;
            else if (timer_pclk!==applied) $fatal(1,"%m PCLK code %0d, expected %0d",timer_pclk,applied);
            half_ps=8000>>applied;
            #(half_ps-1); pclk=0;
            phase_ps=(phase_ps+2*half_ps)%16000;
            clock_switched=clock_request && phase_ps%(16000>>pclk_rate)==0;
            if (clock_switched) applied=pclk_rate;
            #(half_ps); pclk=1;
        end
    end
endmodule
