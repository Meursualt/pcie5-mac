// Exercise all 54 passive settings independently, then force a real PIPE
// transmitter to a compliance rate and check the transition back to Gen1.
module tb_compliance #(parameter int G=5, DELAY=0, F1=62500, parameter bit UPSTREAM=0, MODIFIED=0);
    import pcie_pkg::*;
    bit clk, rst_n, start, poll_config, force_mode, wake, in_poll;
    bit [7:0] peer_request;
    bit [639:0] last_ts;
    wire [2:0] requested_gen, test_gen;
    wire [31:0] test_preset;
    wire [7:0] jitter;
    wire forced, passive, modified, sos;
    always #5 clk=!clk;
    pcie_compliance #(.LANES(8)) select_mode(.clk,.rst_n,.start,.poll_config,.in_poll,
        .enter_compliance(force_mode),.modified_compliance(1'b1),.compliance_sos(1'b1),
        .compliance_preset(4'd8),.target_speed(3'd5),.peer_request,.last_ts,
        .requested_gen,.test_gen,.test_preset,.jitter,.forced,.passive,.modified,.sos);
    bit select_done;
    initial begin
        int speed, p;
        logic [7:0] mask;
        repeat(3) @(negedge clk);
        rst_n=1; start=1;
        for (int i=1;i<=54;i++) begin
            speed=i==1 ? 1 : i<=3 ? 2 : i<=14 ? 3 : i<=34 ? 4 : 5;
            p=i<=2 ? 1 : i==3 ? 0 : i<=14 ? i-4 : i<=25 ? i-15 :
              i<35 ? 4 : i<=45 ? i-35 : 4;
            mask=i==26 || i==46 ? 255 : i>26 && i<=34 ? 1<<(i-27) : i>46 ? 1<<(i-47) : 0;
            @(negedge clk);
            if (!passive || forced || modified || test_gen!==speed ||
                test_preset!=={8{p[3:0]}} || jitter!==mask) $fatal(1,"setting %0d",i);
        end
        @(negedge clk);
        if (test_gen!=1) $fatal(1,"wrap");
        force_mode=1; @(negedge clk);
        if (!forced || !modified || !sos || test_gen!=5 || test_preset!={8{4'd8}})
            $fatal(1,"software settings");
        force_mode=0; peer_request=3; in_poll=1; start=0;
        last_ts[39:32]=8'h1e; last_ts[55:48]=8'hb0; last_ts[135:128]=8'hf8;
        @(negedge clk); peer_request=0; last_ts=0;
        repeat(11) @(negedge clk); start=1; in_poll=0; force_mode=1;
        @(negedge clk);
        if (test_gen!=4 || !modified || test_preset[7:0]!=8'hf6) $fatal(1,"TS1 settings");
        peer_request=0; start=0; poll_config=1; force_mode=0;
        @(negedge clk); poll_config=0; start=1;
        @(negedge clk); start=0;
        if (test_gen!=1) $fatal(1,"reset passive sequence");
        // The last lane supplies the only request. Drop the live TS1
        // before entry so the selector must use the retained offer.
        for (int i=0;i<32;i++) begin
            peer_request=8'h80; in_poll=1;
            last_ts[7*80+33+:5]=5'(i);
            speed=i>=16 ? 5 : i>=8 ? 4 : i>=4 ? 3 : i>=2 ? 2 : 1;
            @(negedge clk); peer_request=0; last_ts=0;
            in_poll=0; start=1;
            @(negedge clk); start=0;
            if (!modified || passive || forced || test_gen!==speed[2:0])
                $fatal(1,"retained rate %0h selected Gen%0d",i,test_gen);
        end
        select_done=1;
    end

    wire phy_status, rx_valid, rx_data_valid, rx_start, rx_idle;
    wire tx_idle, tx_valid, tx_start, detect, tx_compliance;
    wire pclk_change_ok, pclk_change_ack, clock_request;
    wire [4:0] pclk_rate;
    wire [3:0] rate, power, tx_k, rx_k;
    wire [1:0] tx_header, rx_header;
    wire [2:0] rx_status, gen, drive_margin;
    wire [31:0] tx_data, rx_data;
    wire [5:0] state;
    wire [17:0] tx_deemph;
    bit clock_switched, enter=1, send_eios;
    wire loop_data=MODIFIED && state==POLL_COMPLIANCE;
    wire parity_error;
    int wait_cycles, actual_khz=F1, quarters;
    always @(posedge clk) begin
        if (!clock_request) wait_cycles<=0;
        else wait_cycles<=wait_cycles+1;
        clock_switched<=clock_request && wait_cycles>=DELAY;
        if (clock_request && clock_switched) actual_khz<=62500<<pclk_rate;
        if (state==POLL_CHANGE || state==POLL_RETURN) quarters<=quarters+4000000/actual_khz;
        else quarters<=0;
    end
    pipe_channel #(.N(1)) channel(
        .clk,.rst_n,.wake,.present(1'b1),.local_rate(rate),.local_power(power),
        .remote_rate(rate),.remote_power(4'd0),.detect,.tx_idle(!loop_data && !send_eios),
        .tx_valid(send_eios || tx_valid),.tx_start(send_eios || tx_start),
        .eval_req(1'b0),.pclk_change_ack,.pclk_rate,.pclk_change_ok,
        .tx_data(send_eios ? 32'h66666666 : tx_data),.tx_k,.tx_header(send_eios ? 2'd1 : tx_header),
        .phy_status,.rx_valid,
        .rx_data_valid,.rx_start,.rx_idle,.rx_status,.rx_data,.rx_k,.rx_header);
    pcie_phy #(.LANES(1),.ROOT_PORT(!UPSTREAM),.PCLK_GEN1_KHZ(F1)) dut(
        .clk,.rst_n,.enable(1'b1),.presets_ready(1'b1),.target_speed(3'(G)),.retrain(1'b0),.link_disable(1'b0),
        .hot_reset(1'b0),.dl_active(1'b0),.received_dllp(1'b0),.recovery_req(1'b0),.disable_bypass(1'b0),
        .auto_speed_disable(1'b0),.extended_sync(1'b0),.force_eq(1'b0),.select_deemphasis(1'b0),
        .enter_compliance(enter),.modified_compliance(MODIFIED),.compliance_sos(1'b0),.parity_error,
        .compliance_preset(G==2 ? 4'd1 : 4'd7),.tx_margin(3'd3),.drive_margin,.tx_compliance,
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),.phy_status,.rx_valid,
        .rx_data_valid,.rx_start_block(rx_start),.rx_elec_idle(rx_idle),.pclk_change_ok,
        .clock_switched,.clock_request,.pclk_change_ack,.rx_header,.rx_status,.rx_data,.rx_k,
        .tx_data,.tx_k,.tx_header,.tx_detect_rx(detect),.tx_elec_idle(tx_idle),
        .tx_data_valid(tx_valid),.tx_start_block(tx_start),.rate,.power_down(power),.pclk_rate,
        .tx_deemph,.eval_done(1'b0),.eval_good(1'b0),.tx_margin_cmd(15'h4e38),
        .framing_lane(1'b0),.framing_error(1'b0),
        .data_in(32'd0),.k_in(4'd0),.stream_paused(1'b0),.state,.gen);
    int exits, ts_before, cycles;
    always @(posedge clk) begin
        cycles++;
        if (parity_error && state==POLL_COMPLIANCE) $fatal(1,"status byte checked as parity");
        if (state==POLL_DRAIN && tx_valid && !tx_idle) begin
            if (G<=2) begin
                if (tx_k!==15 || tx_data!==32'h7c7c7cbc) $fatal(1,"legacy EIOS");
                exits++;
            end else begin
                if (tx_data!==32'h66666666) $fatal(1,"EIOS");
                if (tx_start) exits++;
            end
        end
        if (enter && state==POLL_ACTIVE && !tx_idle) ts_before++;
        // Two 2 ms idle windows at up to 1 GHz on this 32-bit PIPE.
        if (cycles>4100000) $fatal(1,"compliance timeout state %0d",state);
    end
    initial begin
        wait(rst_n); wake=1; repeat(6) @(negedge clk); wake=0;
        wait(state==POLL_COMPLIANCE && !tx_idle && tx_valid);
        @(posedge clk);
        if (gen!==G || drive_margin!=3 || ts_before!=0) $fatal(1,"forced entry");
        if (G>=2 && (quarters<=4000000 || quarters>8000000))
            $fatal(1,"rate-change idle %0d quarter ns",quarters);
        if (G>=3) begin
            if (!tx_start || tx_header!=1 ||
                tx_data!==(MODIFIED ? (G==5 ? 32'h0 : G==4 ? 32'hffff0000 : 32'hff00ff00) : '1) ||
                tx_deemph!=={6'd8,6'd28,6'd4})
                $fatal(1,"first compliance block");
        end else if (!tx_compliance || tx_data!==32'hb5bcbcbc || tx_k!=7 || tx_deemph!=1)
            $fatal(1,"negative disparity");
        repeat(MODIFIED ? 2250 : 164) @(negedge clk);
        if (MODIFIED && dut.pattern_status!==8'h80) $fatal(1,"lock and error count %h",dut.pattern_status);
        if (UPSTREAM) begin
            send_eios=1;
            @(negedge clk); send_eios=0;
            wait(state==POLL_DRAIN); @(negedge clk);
        end
        enter=0;
        wait(state==POLL_RETURN);
        wait(state==POLL_ACTIVE); @(negedge clk);
        if (gen!=1 || exits!=8 || drive_margin!=0 || quarters<=4000000 || quarters>8000000)
            $fatal(1,"exit G%0d EIOS=%0d quarter ns=%0d",gen,exits,quarters);
        wait(select_done);
        $display("PASS compliance: 54 settings, 32 TS1 rate masks, forced Gen%0d, clock delay %0d, eight EIOS, return",G,DELAY);
        $finish;
    end
endmodule
