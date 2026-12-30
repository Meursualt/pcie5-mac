// Issue Disable Link on each PIPE beat of a live Linkwidth.Start TS1.
// Count the control bit in serialized TS1s, including the old set's tail.
module tb_disable_boundary #(parameter int W=32);
    import pcie_pkg::*;
    localparam int B=W/8;
    bit clk, rst_n, link_disable;
    wire [5:0] state;
    wire [3:0] request, sent, block_offset;
    wire [7:0] control, rates, link_id, lane_id;
    wire [W-1:0] tx_data;
    wire [B-1:0] tx_k;
    wire detect, tx_enable, finished, pad_link, pad_lane, force_exit, reset_interval;
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire second=state==POLL_CONFIG;
    int sets, exits;
    always #1 clk=!clk;
    always @(posedge clk) begin
        if (!rst_n) begin sets=0; exits=0; end
        else if (tx_enable && state==DISABLED) begin
            if (sent==OS_TS1 && block_offset==5/B*B && tx_data[8*(5%B)+1]) sets++;
            if (sent==OS_EIOS && finished) begin
                if (!(&tx_k) || tx_data!==W'(32'h7c7c7cbc>>(8*block_offset))) $fatal(1,"bad EIOS tail");
                exits++;
            end
        end
    end
    pcie_ltssm #(.LANES(1),.PIPE_WIDTH(W),.MAX_GEN(1),.ROOT_PORT(1)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed(3'd1),.retrain(1'b0),.link_disable,
        .hot_reset(1'b0),.dl_active(1'b0),.recovery_req(1'b0),.received_dllp(1'b0),
        .disable_bypass(1'b0),.auto_speed_disable(1'b0),.extended_sync(1'b0),.force_eq(1'b0),
        .select_deemphasis(1'b0),.enter_compliance(1'b0),.modified_compliance(1'b0),
        .compliance_sos(1'b0),.compliance_preset(4'b0),.tx_margin(3'b0),.loop_end(1'b0),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),.clock_request(1'b0),.target_pclk(5'($clog2(4/B))),
        .pclk_rate(5'($clog2(4/B))),.gen(3'd1),
        .at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready(1'b1),.detect_done(detect),.detected(1'b1),.rx_elec_idle(1'b0),
        .rx_valid(1'b1),.os_valid(polling),.inverted(1'b0),.ts2(second),.link_pad(polling),
        .lane_pad(polling),.disable_pair(1'b0),.os_kind(second ? pcie_pkg::OS_TS2 : pcie_pkg::OS_TS1),
        .os_tail(4'b0),.run(polling ? 4'd8 : 4'd0),.idles(4'b0),.last_ts(80'b0),.set_start(tx_enable && block_offset==0),
        .finished,
        .stream_paused(1'b0),.packet_start(1'b0),.sent,.eq_accepted(1'b1),.setting_error(1'b0),
        .state,.detect,.tx_enable,.request,.control,.rates,.link_id,.lane_id,.pad_link,.pad_lane,
        .force_exit,.reset_interval);
    pcie_phy_tx #(.LANES(1),.PIPE_WIDTH(W)) tx(
        .clk,.rst_n,.state,.gen(3'd1),.step(tx_enable),.idle(!tx_enable),.request,
        .force_exit,.reset_interval,.in_stream(1'b0),.stop_stream(1'b0),.stream_paused(1'b0),
        .link_id,.lane_id,.n_fts(8'd32),.rates,.control,.pad_link,.pad_lane,.eq(31'b0),
        .margin(15'b0),.test_preset(4'b0),.pattern_status(8'b0),.jitter(1'b0),.loop_noise(1'b0),
        .modified(1'b0),.sos(1'b0),.seed_index(3'b0),.disable_scramble(1'b0),.precode(1'b0),
        .stream_data({W{1'b0}}),.stream_k({B{1'b0}}),.sent,.finished,.block_offset,.tx_data,.tx_k);
    initial begin
        for (int offset=0;offset<16;offset+=B) begin
            rst_n=0; link_disable=0;
            repeat(3) @(negedge clk); rst_n=1;
            do @(negedge clk); while (state!=CFG_WIDTH_START || sent!=OS_TS1 || block_offset!=offset);
            link_disable=1;
            wait(!tx_enable); @(negedge clk);
            if (state!=DISABLED || sets<16 || sets>32 || exits!=1)
                $fatal(1,"W=%0d offset=%0d Disable TS1=%0d EIOS=%0d",W,offset,sets,exits);
            $display("PASS W=%0d offset=%0d Disable TS1=%0d EIOS=%0d",W,offset,sets,exits);
        end
        $finish;
    end
    initial #(650000/B/B) $fatal(1,"timeout state=%0d",state);
endmodule
