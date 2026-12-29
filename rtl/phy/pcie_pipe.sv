// Original PIPE 5.1, common PCLK driven into the PHY. A command is held
// until every lane has returned its own PhyStatus response (secs. 8 and 10).
module pcie_pipe #(
    parameter int LANES = 4,
    parameter int PIPE_WIDTH = 32,
    parameter int PCLK_MIN_KHZ = 62500,
    parameter int PCLK_GEN1_KHZ=0, PCLK_GEN2_KHZ=0, PCLK_GEN3_KHZ=0, PCLK_GEN4_KHZ=0,
    parameter bit HANDSHAKE_ALL_RATES = 0
) (
    input  logic clk, rst_n,
    input  logic [2:0] target_gen,       // 1..5
    input  logic [3:0] target_power,     // P0, P0s, P1 or P2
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
    output logic [4:0] pclk_rate, timer_pclk,
    output logic [LANES-1:0] tx_detect_rx, tx_elec_idle, rx_standby,
    output logic [LANES-1:0] tx_data_valid, tx_start_block,
    output logic tx_step, block_start
);
    localparam int W = $clog2(PIPE_WIDTH / 8);
    localparam int MIN_CLK = $clog2(PCLK_MIN_KHZ / 62500);
    localparam int WORDS = 128 / PIPE_WIDTH;
    localparam logic [3:0] P0 = 0, P1 = 2, P2 = 3;

    // Table 3-1. A bit in 'allowed' represents 62.5 MHz * 2^index.
    // Zero selects the lowest legal clock at or above the requested floor.
    function automatic logic [4:0] clock_code(input int khz, input logic [6:0] allowed);
        clock_code=31;
        for (int i=6;i>=0;i--)
            if (allowed[i] && (62500<<i)>=PCLK_MIN_KHZ && (khz==0 || khz==(62500<<i)))
                clock_code=5'(i);
    endfunction
    localparam logic [4:0] CLK1=clock_code(PCLK_GEN1_KHZ,W==0 ? 7'h7c : W==1 ? 7'h0e : 7'h05);
    localparam logic [4:0] CLK2=clock_code(PCLK_GEN2_KHZ,W==0 ? 7'h78 : W==1 ? 7'h0c : 7'h06);
    localparam logic [4:0] CLK3=clock_code(PCLK_GEN3_KHZ,W==0 ? 7'h70 : W==1 ? 7'h18 : 7'h0c);
    localparam logic [4:0] CLK4=clock_code(PCLK_GEN4_KHZ,W==0 ? 7'h60 : W==1 ? 7'h10 : 7'h08);
    if (CLK1==31 || CLK2==31 || CLK3==31 || CLK4==31)
        initial $fatal(1,"Illegal rate, width or PCLK combination for Original PIPE");
    if (!(LANES == 1 || LANES == 2 || LANES == 4 || LANES == 8 || LANES == 16))
        initial $fatal(1, "LANES must be 1/2/4/8/16");
    if (!(PIPE_WIDTH == 8 || PIPE_WIDTH == 16 || PIPE_WIDTH == 32))
        initial $fatal(1, "PIPE_WIDTH must be 8/16/32");
    if ((62500 << MIN_CLK) != PCLK_MIN_KHZ || PCLK_MIN_KHZ < 62500 ||
        MIN_CLK > (W == 0 ? 6 : W == 1 ? 3 : 2))
        initial $fatal(1, "Unsupported PCLK floor");

    typedef enum logic [2:0] {RESET, IDLE, RATE_CHANGE, POWER_CHANGE, DETECT, REPORT, DRAIN} state_t;
    state_t state;
    logic [LANES-1:0] pending;
    logic clock_done;
    wire switch_needed=HANDSHAKE_ALL_RATES || pclk_rate!=timer_pclk || clock_done;
    assign clock_request=state==RATE_CHANGE && switch_needed && !clock_done && &pclk_change_ok;
    // PIPE 5.1 8.9: P2 holds PhyStatus and RxStatus until TxDetectRx
    // drops. Synchronize the qualifier, then sample the held status bus.
    // Flush the power-entry pulse before starting a new detection.
    wire async_detect=state==DETECT && power_down==P2;
    (* async_reg="true" *) logic [LANES-1:0] detect_meta, detect_sync;
    always_ff @(posedge clk) begin
        if (async_detect || state==DRAIN) begin
            detect_meta<=phy_status;
            detect_sync<=detect_meta;
        end else begin
            detect_meta<='0;
            detect_sync<='0;
        end
    end
    wire [LANES-1:0] response=async_detect ? detect_sync :
                              state==RATE_CHANGE && switch_needed ?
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
            tx_detect_rx <= '0;
            timer_pclk <= CLK1;
            clock_done <= 0;
            pclk_change_ack <= 0;
        end else case (state)
            RESET: if (!(|phy_status)) state <= IDLE;
            IDLE: begin
                clock_done <= 0;
                if ((changing_rate || changing_power) && payload_slot) begin
                    // Change rate before power, keeping TX idle and RX in standby.
                    if (changing_rate && (power_down == P0 || power_down == P1)) begin
                        rate <= {1'b0, target_gen} - 4'd1;
                        state <= RATE_CHANGE;
                    end else begin
                        // PIPE 5.1 section 8.3. Return through P0 between
                        // lower power states, including P2 to Detect (P1).
                        power_down <= changing_rate || (power_down!=P0 && target_power!=P0) ?
                                      P0 : target_power;
                        state <= POWER_CHANGE;
                    end
                    pending <= '1;
                end else if (detect && ready && rate==0 && (power_down==P1 || power_down==P2)) begin
                    // Register the shared command for the asynchronous P2 PHY.
                    tx_detect_rx <= '1;
                    pending <= '1;
                    state <= DETECT;
                end
            end
            RATE_CHANGE, POWER_CHANGE, DETECT: begin
                if (clock_request && clock_switched) begin
                    timer_pclk <= pclk_rate;
                    clock_done <= 1;
                    pclk_change_ack <= '1;
                end else pclk_change_ack <= pclk_change_ack & pclk_change_ok;
                pending <= pending & ~response;
                if (state == DETECT)
                    for (int i=0; i<LANES; i++)
                        if (pending[i] && response[i])
                            detected[i] <= rx_status[i*3+:3] == 3'b011;
                if (!(|(pending & ~response)) && !(|pclk_change_ok)) begin
                    if (state == DETECT) begin
                        tx_detect_rx <= '0;
                        if (async_detect) state <= DRAIN;
                        else state <= REPORT;
                    end else state <= IDLE;
                end
            end
            DRAIN: if (!(|detect_sync)) state <= REPORT;
            REPORT: state <= IDLE;
            default: state <= RESET;
        endcase
    end

    // Each active beat carries PIPE_WIDTH bits per lane. At Gen3+ the
    // two header bits per block use one extra beat per 64 payload beats.
    wire [4:0] native_clk = {1'b0,rate} + (5'd2 - 5'(W));
    always @* case (rate)
        0: pclk_rate=CLK1;
        1: pclk_rate=CLK2;
        2: pclk_rate=CLK3;
        3: pclk_rate=CLK4;
        default: pclk_rate=native_clk;
    endcase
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
