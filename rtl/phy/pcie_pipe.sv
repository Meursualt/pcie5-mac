// Original PIPE 5.1, common PCLK driven into the PHY. A command is held
// until every lane has returned its own PhyStatus pulse (secs. 8 and 10).
module pcie_pipe #(
    parameter int LANES = 4,
    parameter int PIPE_WIDTH = 32,
    parameter int PCLK_MIN_KHZ = 62500,
    parameter bit HANDSHAKE_ALL_RATES = 0
) (
    input  logic clk, rst_n,
    input  logic [2:0] target_gen,       // 1..5
    input  logic [3:0] target_power,     // P0, P0s or P1
    input  logic detect,
    input  logic [LANES-1:0] tx_enable,
    input  logic [LANES-1:0] phy_status,
    input  logic [LANES-1:0] pclk_change_ok,
    input  logic clock_switched,
    output logic clock_request,
    output logic [LANES-1:0] pclk_change_ack,
    input  logic [LANES*3-1:0] rx_status,
    output logic ready, detect_done,
    output logic [LANES-1:0] detected,
    output logic [3:0] rate, power_down,
    output logic [1:0] width,
    output logic [4:0] pclk_rate,
    output logic [LANES-1:0] tx_detect_rx, tx_elec_idle, rx_standby,
    output logic [LANES-1:0] tx_data_valid, tx_start_block,
    output logic tx_step, block_start
);
    localparam int W = $clog2(PIPE_WIDTH / 8);
    localparam int MIN_CLK = $clog2(PCLK_MIN_KHZ / 62500);
    localparam int WORDS = 128 / PIPE_WIDTH;
    localparam logic [3:0] P0 = 0, P1 = 2;

    // Table 3-1. Gen1 at 32 bits jumps from 62.5 directly to 250 MHz.
    if (!(LANES == 1 || LANES == 2 || LANES == 4 || LANES == 8 || LANES == 16))
        initial $fatal(1, "LANES must be 1/2/4/8/16");
    if (!(PIPE_WIDTH == 8 || PIPE_WIDTH == 16 || PIPE_WIDTH == 32))
        initial $fatal(1, "PIPE_WIDTH must be 8/16/32");
    if ((62500 << MIN_CLK) != PCLK_MIN_KHZ || PCLK_MIN_KHZ < 62500 ||
        MIN_CLK > (W == 0 ? 6 : W == 1 ? 3 : 2))
        initial $fatal(1, "Unsupported PCLK floor");

    typedef enum logic [2:0] {RESET, IDLE, RATE_CHANGE, POWER_CHANGE, DETECT, REPORT} state_t;
    state_t state;
    logic [LANES-1:0] pending;
    logic [4:0] old_clk;
    logic clock_done;
    wire switch_needed=HANDSHAKE_ALL_RATES || pclk_rate!=old_clk;
    assign clock_request=state==RATE_CHANGE && switch_needed && !clock_done && &pclk_change_ok;
    wire [LANES-1:0] response=state==RATE_CHANGE && switch_needed ?
                              phy_status & pclk_change_ack : phy_status;
    wire changing_rate = rate != {1'b0, target_gen} - 4'd1;
    wire changing_power = power_down != target_power;
    wire [LANES-1:0] requested = (ready && power_down == P0) ? tx_enable : '0;
    logic [LANES-1:0] active_q;
    logic [3:0] delay_count;
    logic [6:0] beat;
    wire slot = delay_count == 0;
    wire payload_slot = slot && !beat[6];
    // After another lane has started, a new lane must join just after
    // the header compensation slot, with an empty PHY buffer (8.26).
    wire can_join = rate < 2 || beat == 0;
    wire [LANES-1:0] enabled = payload_slot ?
        requested & (active_q | {LANES{can_join}}) : active_q;
    assign width = W[1:0];
    assign ready = state == IDLE && !changing_rate && !changing_power;
    assign detect_done = state == REPORT;
    assign tx_detect_rx = state == DETECT ? pending : '0;
    assign rx_standby = {LANES{power_down == P0 &&
        (state == RATE_CHANGE || (state == IDLE && changing_rate && payload_slot))}};
    assign tx_elec_idle = ~enabled;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= RESET;
            rate <= 0;
            power_down <= P1;
            pending <= '0;
            detected <= '0;
            old_clk <= 0;
            clock_done <= 0;
            pclk_change_ack <= 0;
        end else case (state)
            RESET: if (!(|phy_status)) state <= IDLE;
            IDLE: begin
                old_clk <= pclk_rate;
                clock_done <= 0;
                if ((changing_rate || changing_power) && payload_slot) begin
                    // Change rate before power, keeping TX idle and RX in standby.
                    if (changing_rate && (power_down == P0 || power_down == P1)) begin
                        rate <= {1'b0, target_gen} - 4'd1;
                        state <= RATE_CHANGE;
                    end else begin
                        power_down <= changing_rate ? P0 : target_power;
                        state <= POWER_CHANGE;
                    end
                    pending <= '1;
                end else if (detect && power_down == P1) begin
                    pending <= '1;
                    state <= DETECT;
                end
            end
            RATE_CHANGE, POWER_CHANGE, DETECT: begin
                if (clock_request && clock_switched) begin
                    clock_done <= 1;
                    pclk_change_ack <= '1;
                end else pclk_change_ack <= pclk_change_ack & pclk_change_ok;
                pending <= pending & ~response;
                if (state == DETECT)
                    for (int i=0; i<LANES; i++)
                        if (pending[i] && phy_status[i])
                            detected[i] <= rx_status[i*3+:3] == 3'b011;
                if (!(|(pending & ~response)) && !(|pclk_change_ok)) begin
                    if (state == DETECT) state <= REPORT;
                    else state <= IDLE;
                end
            end
            REPORT: state <= IDLE;
            default: state <= RESET;
        endcase
    end

    // Each active beat carries PIPE_WIDTH bits per lane. At Gen3+ the
    // two header bits per block use one extra beat per 64 payload beats.
    wire [4:0] native_clk = {1'b0,rate} + (5'd2 - 5'(W));
    wire [4:0] floor_clk = (W == 2 && MIN_CLK == 1 && rate == 0) ? 5'd2 : 5'(MIN_CLK);
    if (MIN_CLK<=2-W) assign pclk_rate=native_clk;
    else assign pclk_rate=native_clk<floor_clk ? floor_clk : native_clk;
    wire [3:0] throttle = 4'((5'd1 << (pclk_rate - native_clk)) - 1'b1);
    wire active = |enabled;
    assign tx_step = active && payload_slot;
    assign block_start = tx_step && beat[$clog2(WORDS)-1:0] == 0;
    assign tx_data_valid = {LANES{payload_slot}};
    assign tx_start_block = enabled & {LANES{block_start && rate >= 2}};

    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) active_q <= '0;
        else active_q <= enabled;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            delay_count <= 0;
            beat <= 0;
        end else if (!active) begin
            delay_count <= 0;
            beat <= 0;
        end else if (slot) begin
            delay_count <= throttle;
            beat <= beat[6] || (rate < 2 && beat == 63) ? 0 : beat + 1'b1;
        end else delay_count <= delay_count - 1'b1;
    end
endmodule
