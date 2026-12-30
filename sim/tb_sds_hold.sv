// Base 5.0 4.2.6.4.5, 4.2.2.3.2. Direct Hot Reset or Link Disable on either
// side of the first accepted SDS symbol during Recovery.Idle.
module tb_sds_hold #(parameter int G=3, parameter bit DISABLE=0);
    timeunit 1ps;
    timeprecision 1ps;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    bit clk, rst_n, direct;
    wire [3:0] rate, power_down, target_power, request, sent, offset, run;
    wire [2:0] gen=rate[2:0]+1'b1;
    wire [2:0] target_gen;
    wire [4:0] pclk_rate, timer_pclk;
    wire [5:0] state;
    wire [7:0] rates, control, link_id, lane_id, tx_data, data;
    wire [1:0] tx_header;
    wire [79:0] last_ts;
    wire detect, tx_enable, link_up, in_l0, stop_stream, clear_runs, force_exit, reset_interval;
    wire step, change, ready, detect_done, idle, detected, probe, ack, tx_valid, start;
    wire finished, stream_step, pause_req, stream_paused, data_k;
    wire ts2, link_pad, lane_pad, disable_pair, pad_link, pad_lane;
    bit [3:0] prior_rate, prior_power=2;
    always #(rst_n ? 8000>>timer_pclk : 2000) clk=!clk;
    always @(posedge clk) begin
        prior_rate<=rate;
        prior_power<=power_down;
    end

    // At 4 GHz the 8-bit bus can pause 3 cycles at Gen3 and 1 at Gen4.
    pcie_pipe #(.LANES(1),.PIPE_WIDTH(8),.PCLK_GEN3_KHZ(4000000),.PCLK_GEN4_KHZ(4000000),.HANDSHAKE_ALL_RATES(1)) pipe_ctl(
        .clk,.rst_n,.target_gen,.target_power,.detect,.tx_enable,.power_down,.rate,
        .phy_status(!rst_n || prior_power!=power_down || probe || ack),
        .pclk_change_ok(prior_rate!=rate),.pclk_change_ack(ack),.clock_request(change),
        .clock_switched(change),.rx_status(3'b011),.tx_detect_rx(probe),.detected,.detect_done,
        .pclk_rate,.timer_pclk,.ready,.tx_elec_idle(idle),.tx_step(step),
        .tx_data_valid(tx_valid),.tx_start_block(start));

    // Drive the receive events needed to reach Recovery.Idle.
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire pad=polling || state==CFG_WIDTH_START || state==CFG_WIDTH_ACCEPT;
    wire second=sent==OS_TS2;
    wire [1:0] ec=state==EQ1 ? 1 : state==EQ2 || state==EQ3 ? 3 : 0;
    wire [31:0] info=gen<3 ? {4{second ? TS2_ID : TS1_ID}} :
                     second ? 32'h45454500 : {^ec,29'd0,ec};
    wire [79:0] ts={info,8'd0,rates[7],1'b0,rate_mask(3'(G)),1'b0,8'd32,16'd0,gen<3 ? COM : second ? TS2 : TS1};
    wire os_valid=state==RC_WAIT || (finished && (sent==OS_TS1 || second));
    wire [3:0] os_kind=state==RC_WAIT ? OS_EIOS : sent;
    pcie_ts_watch #(.PIPE_WIDTH(8)) watch(
        .clk,.rst_n,.clear(clear_runs),.legacy(gen<3),.check_retimers(1'b0),.state,
        .os_valid,.inverted(1'b0),.pad_link(polling),.pad_lane(pad),.os_kind,.ts,.keep(1'b0),
        .run,.ts2,.link_pad,.lane_pad,.disable_pair,.last(last_ts));
    pcie_ltssm #(.LANES(1),.PIPE_WIDTH(8),.ROOT_PORT(1),.MAX_GEN(G)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed(3'(G)),.retrain(1'b0),.link_disable(DISABLE && direct),.hot_reset(!DISABLE && direct),
        .dl_active(link_up),.recovery_req(1'b0),.received_dllp(1'b0),.disable_bypass(1'b1),
        .auto_speed_disable(1'b0),.extended_sync(1'b0),.force_eq(1'b0),.select_deemphasis(1'b0),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'd0),.tx_margin(3'd0),.loop_end(1'b0),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),.clock_request(change),.target_pclk(pclk_rate),
        .pclk_rate(timer_pclk),.gen,.at_p1(power_down==2),.pipe_ready(ready),.detect_done,
        .target_power,.detected,.rx_elec_idle(1'b0),.rx_valid(1'b1),.os_valid,.inverted(1'b0),
        .disable_pair,.ts2,.link_pad,.lane_pad,.os_tail(4'b0),.os_kind,.run,.idles(4'd8),.last_ts,
        .set_start(step && offset==0),.finished,.stop_stream,.stream_paused,.packet_start(1'b0),
        .sent,.eq_accepted(1'b1),.setting_error(1'b0),.state,.target_gen,.detect,.tx_enable,
        .request,.rates,.lane_id,.link_up,.in_l0,.force_exit,.reset_interval,.link_id,.control,
        .pad_link,.pad_lane,.clear_runs);

    wire in_stream=in_l0 || stop_stream || ((state==CFG_IDLE || state==RC_IDLE) && request==OS_DATA);
    pcie_tx_framer #(.LANES(1),.PIPE_WIDTH(8)) frame(
        .clk,.rst_n,.link_up,.legacy(gen<3),.link_width(5'd1),.valid(1'b0),.is_dllp(1'b0),
        .packet(1184'd0),.dllp(32'd0),.dwords(11'd0),.seq(12'd0),.lcrc(32'd0),
        .step(stream_step && in_stream),.pause_req,.block_offset(offset),.paused(stream_paused),.data,.data_k);
    pcie_phy_tx #(.LANES(1),.PIPE_WIDTH(8)) tx(
        .clk,.rst_n,.step,.state,.gen,.idle,.request,.force_exit,.reset_interval,
        .in_stream,.stop_stream,.stream_paused,.link_id,.n_fts(8'd32),.rates,.control,.pad_link,.pad_lane,.lane_id,
        .eq(31'd0),.margin(15'd0),.test_preset(4'd0),.pattern_status(8'd0),.jitter(1'b0),
        .loop_noise(1'b0),.modified(1'b0),.sos(1'b0),.seed_index(3'd0),.disable_scramble(1'b0),
        .precode(1'b0),.stream_data(data),.stream_k(data_k),.stream_step,.pause_req,
        .tx_data,.tx_header,.block_offset(offset),.finished,.sent);

    // Independently decode serialized data and TS1 symbol 5 on pin 0.
    logic [22:0] lfsr, advance;
    logic [7:0] mask;
    bit skip, exit_idle;
    always @* begin
        advance=lfsr;
        for (int i=0;i<8;i++) begin
            mask[i]=advance[22];
            advance={advance[21:0],1'b0} ^ (mask[i] ? 23'h210125 : 0);
        end
    end
    wire first_skip=tx_header==HDR_OS && tx_data==skp_id(gen);
    always @(posedge clk) begin
        if (!rst_n || idle || gen<3) lfsr<=23'h1dbfbc;
        else if (tx_valid) begin
            if (start) begin
                skip<=first_skip;
                exit_idle<=tx_header==HDR_OS && tx_data==EIEOS;
            end
            if (finished && exit_idle) lfsr<=23'h1dbfbc;
            else if (!(start ? first_skip : skip)) lfsr<=advance;
        end
    end

    task automatic check_block(input logic [3:0] kind);
        logic [127:0] pins, raw;
        for (int j=0;j<16;j++) begin
            do @(posedge clk); while (!tx_valid);
            if (idle || start!==(j==0) || sent!==kind ||
                tx_header!==(j==0 ? (kind==OS_DATA ? HDR_DATA : HDR_OS) : 0))
                $fatal(1,"expected block %0d byte %0d, saw %0d state %0d header %b",kind,j,sent,state,tx_header);
            pins[8*j+:8]=tx_data;
            raw[8*j+:8]=tx_data ^ mask;
            if (stream_paused!==(kind==OS_DATA && j==15)) $fatal(1,"EDS handshake byte %0d",j);
        end
        case (kind)
            OS_CTL: if (pins[95:0]!=={12{skp_id(gen)}} || pins[103:96]!==SKP_CTL) $fatal(1,"Control SKP");
            OS_SDS: if (pins!==sds_pattern(gen)) $fatal(1,"SDS");
            OS_DATA: if (raw!=={EDS_TOKEN,96'd0}) $fatal(1,"Idle/EDS %h",raw);
            OS_EIEOS: if (pins!==exit_pattern(gen)) $fatal(1,"EIEOS");
            OS_TS1: if (pins[7:0]!==TS1 || raw[41:40]!=={DISABLE,!DISABLE} ||
                        state!==(DISABLE ? DISABLED : HOT_RESET)) $fatal(1,"directed TS1 %h",raw);
        endcase
    endtask

    initial begin
        for (int when_req=0;when_req<(G==3 ? 3 : 2);when_req++) begin
            rst_n=0; direct=0;
            repeat(3) @(negedge clk); rst_n=1;
            wait(state==RC_IDLE && gen==G);
            @(negedge clk);
            if (G>=4) begin
                check_block(OS_CTL);
                @(negedge clk);
            end
            if (sent!=OS_SDS) $fatal(1,"expected SDS pending");
            if (when_req==1) begin
                fork
                    begin
                        do @(posedge clk); while (!start);
                        @(negedge clk); direct=1;
                    end
                    check_block(OS_SDS);
                join
                check_block(OS_DATA);
                repeat(G==5 ? 2 : 1) check_block(OS_EIEOS);
            end else begin
                if (when_req==2) begin
                    if (tx_valid) $fatal(1,"no empty cycle");
                    @(negedge clk);
                    if (tx_valid) $fatal(1,"no second empty cycle");
                end
                direct=1;
            end
            check_block(OS_TS1);
            @(negedge clk);
            $display("PASS Gen%0d x1 W8 Disable=%0d timing=%0d",G,DISABLE,when_req);
        end
        $finish;
    end
    initial begin
        repeat(300000) @(posedge clk);
        $fatal(1,"timeout state %0d Gen%0d",state,gen);
    end
endmodule
