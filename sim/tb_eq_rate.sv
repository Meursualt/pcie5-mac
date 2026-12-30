// Base 5.0 4.2.6.4.1 and 4.2.6.4.4. Reuse a trained rate after an
// EP-initiated change. The RP arms Perform without a second Retrain.
module tb_eq_rate #(parameter int G=5, parameter bit EXT=0, LOWER=0, TOGETHER=0);
    import pcie_pkg::*;
    bit clk, rst_n, write, arm, peer, lower, restored;
    bit [11:0] addr;
    bit [31:0] wdata;
    bit [2:0] gen=1;
    wire [31:0] rdata;
    wire [5:0] state;
    wire [2:0] target_speed, target_gen, proposed_gen, preset_gen, eq_done, eq_event;
    wire [11:0] eq_status;
    wire [4:0] pclk_rate=5'(gen-1);
    wire [7:0] rates, link_id, lane_id, control;
    wire [3:0] request, sent, offset, run, tx_k;
    wire force_eq, retrain, extended_sync, auto_speed_disable;
    wire detect, active, link_up, in_l0, tx_enable, stop_stream, clear_runs;
    wire finished, pad_link, pad_lane, force_exit, reset_interval;
    wire request_eq, preset_exchange, restore_eq, restart_eq, eval_req, accepted;
    wire [30:0] eq;
    wire [79:0] last_ts;
    wire ts2, link_pad, lane_pad, disable_pair;
    wire [31:0] tx_data, decoded;
    wire [1:0] tx_header;
    wire start_set=tx_enable && offset==0;
    wire paused=stop_stream && finished;
    always #5 clk=!clk;
    always @(posedge clk) gen<=target_gen;

    pcie_config #(.ROOT_PORT(1),.MAX_GEN(G),.LANES(1)) cfg(
        .clk,.rst_n,.hot_reset(1'b0),.write,.addr,.be(4'd1),.wdata,.rdata,.state,.gen,
        .link_width(5'd1),.link_up,.dl_active(link_up),.dl_up(link_up),.tx_precode(1'b0),
        .eq_status,.eq_event,.enhanced_rx(2'b0),.bw_event(2'b0),.gen2_deemphasis(1'b0),
        .retimers(2'b0),.pme(1'b0),.force_eq,.retrain,.target_speed,.extended_sync,.auto_speed_disable);

    // The EP always advertises its maximum. Its first TS1 in L0 precedes
    // the RP's speed_change. During setup it simply answers RP requests.
    wire kick=peer && in_l0;
    wire change=rates[7] || (peer && gen==G-1);
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire pad=polling || state==CFG_WIDTH_START || state==CFG_WIDTH_ACCEPT;
    wire second=request==OS_TS2;
    wire [7:0] rate={change,1'b0,rate_mask(3'(lower && second ? G-1 : G)),1'b0};
    wire [31:0] fields=gen<3 ? {4{second ? TS2_ID : TS1_ID}} :
                       second ? 32'h45454500 : state==EQ1 ? 32'h000c2821 :
                       state==EQ2 || state==EQ3 ? 32'h80280023 : 32'h00280020;
    wire [79:0] ts={fields,8'b0,rate,8'd32,pad ? PAD : 8'd0,polling ? PAD : 8'd0,
                    gen<3 ? COM : second ? TS2 : TS1};
    wire [3:0] os_kind=state==RC_WAIT ? OS_EIOS : second ? OS_TS2 : OS_TS1;
    wire os_valid=kick || state==RC_WAIT || (finished && (sent==OS_TS1 || sent==OS_TS2));
    pcie_ts_watch watch(
        .clk,.rst_n,.clear(clear_runs),.legacy(gen<3),.check_retimers(1'b0),.state,
        .os_valid,.inverted(1'b0),.pad_link(polling),.pad_lane(pad),.os_kind,.ts,
        .keep(4'd0),.run,.ts2,.link_pad,.lane_pad,.disable_pair,.last(last_ts));
    pcie_ltssm #(.ROOT_PORT(1),.MAX_GEN(G),.LANES(1)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed,.retrain,.link_disable(1'b0),.hot_reset(1'b0),
        .dl_active(link_up),.recovery_req(1'b0),.received_dllp(1'b0),.disable_bypass(1'b1),
        .auto_speed_disable,.extended_sync,.force_eq,.select_deemphasis(1'b0),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'b0),.tx_margin(3'b0),.loop_end(1'b0),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),.clock_request(1'b0),
        .target_pclk(pclk_rate),.pclk_rate,.gen,.at_p1(state<=pcie_pkg::DET_REPEAT),
        .pipe_ready(1'b1),.detect_done(detect),.detected(1'b1),.rx_elec_idle(1'b0),
        .rx_valid(1'b1),.os_valid,.inverted(1'b0),.ts2,.link_pad,.lane_pad,.disable_pair,
        .os_kind,.os_tail(4'b0),.run,.idles(4'd8),.last_ts,.set_start(start_set),
        .finished,.stream_paused(paused),.packet_start(1'b0),.sent,.eq_accepted(accepted),
        .setting_error(1'b0),.state,.target_gen,.detect,.tx_enable,.active,.link_up,.in_l0,
        .clear_runs,.request,.stop_stream,.eq_event,.eq_status,.rates,.proposed_gen,.preset_exchange,
        .eq_done,.request_eq,.restore_eq,.restart_eq,.rx_preset_gen(preset_gen),.pad_lane,.pad_link,
        .lane_id,.link_id,.control,.force_exit,.reset_interval);
    pcie_equalizer #(.ROOT_PORT(1)) tuner(
        .clk,.rst_n,.state,.gen,.active,.proposed_gen,.preset_gen,.pclk_rate,
        .tx_precode(1'b0),.select_deemphasis(1'b0),.test_preset(4'b0),.taps_ready(1'b1),
        .ts(last_ts),.ts2,.run,.tx_ts1(start_set && sent==OS_TS1),.rx_ts1(os_valid && os_kind==OS_TS1),
        .eval_done(eval_req),.eval_good(1'b1),.eval_req,.accepted,.request_eq,.preset_exchange,
        .restore_eq,.restart_eq,.eq);

    pcie_phy_tx #(.LANES(1)) tx(
        .clk,.rst_n,.step(tx_enable),.state,.gen,.idle(!tx_enable),.request,.force_exit,.reset_interval,
        .in_stream(in_l0 || stop_stream),.stop_stream,.stream_paused(paused),
        .link_id,.n_fts(8'd32),.rates,.control,.pad_link,.pad_lane,.lane_id,.eq,
        .margin(15'd0),.test_preset(4'd0),.pattern_status(8'd0),.jitter(1'b0),
        .loop_noise(1'b0),.modified(1'b0),.sos(1'b0),.seed_index(3'd0),.disable_scramble(1'b0),
        .precode(1'b0),.stream_data(32'd0),.stream_k(4'd0),
        .tx_data,.tx_header,.tx_k,.block_offset(offset),.finished,.sent);
    pcie_lane_codec #(.RX(1)) decode(
        .shortened('0),.clk,.rst_n,.idle(!tx_enable),.step(tx_enable),.clear_parity(1'b0),.skp_check(4'b0),
        .gen,.seed_index(3'd0),.disable_scramble(1'b0),.precode(1'b0),.start_block(start_set),
        .header(tx_header),.data_k(tx_k),.data_in(tx_data),.controls({tx_k,tx_data}),.data_out(decoded));

    // Byte 0 identifies TS1/TS2, bytes 4 through 7 are on the second beat.
    int ts1s, ts2s;
    bit phase1;
    logic [7:0] kind;
    always @(posedge clk) if (arm) begin
        if (retrain || !link_up) $fatal(1,"unexpected Retrain or LinkDown");
        if (state==EQ1) begin
            if (gen!=G || force_eq!==0 || rdata[0]!==0) $fatal(1,"EQ1 Gen%0d Perform=%b",gen,rdata[0]);
            phase1=1;
        end else if (!phase1 && rdata[0]!==1) $fatal(1,"Perform cleared before EQ1");
        if (lower && !peer && state==RC_LOCK) begin
            if (restore_eq!==1'b1 || gen!=G-1) $fatal(1,"lower rate lost cached settings");
            restored=1;
        end
        if (peer && gen==G-1 && (state==RC_LOCK || state==RC_CONFIG)) begin
            if (start_set) kind=tx_header==HDR_OS ? decoded[7:0] : 0;
            if (offset==4 && decoded[7] && kind==TS1) begin
                ts1s++;
                if (decoded[23]!==1'b1) $fatal(1,"missing TS1 Redo");
            end
            if (offset==4 && kind==TS2) begin
                if (decoded[7]!==1'b1 || decoded[5:1]!==rate_mask(3'(G)) || decoded[31:24]!==8'ha0)
                    $fatal(1,"EQ TS2 rate=%h preset=%h",decoded[7:0],decoded[31:24]);
            end
            if (finished && kind==TS2) ts2s++;
        end
    end
    task automatic wr(input logic [11:0] a, input logic [31:0] d);
        addr=a; wdata=d; write=1;
        @(negedge clk); write=0;
    endtask
    task automatic change_rate(input bit decline);
        ts1s=0; ts2s=0;
        lower=decline; peer=1;
        wait(state==RC_EIOS); @(negedge clk); peer=0;
        wait(in_l0); @(negedge clk);
        // The first remote TS2 ends with our first TS2. The next
        // 128 responses must be complete before changing speed.
        if ((EXT && !ts1s) || ts2s<129) $fatal(1,"Redo TS1=%0d EQ TS2=%0d",ts1s,ts2s);
        $display("Gen%0d to Gen%0d Redo TS1=%0d EQ TS2=%0d",G-1,gen,ts1s,ts2s);
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wr(12'h090,32+G);
        wait(in_l0 && gen==G); repeat(2) @(negedge clk);
        wr(12'h090,32+G-1);
        wr(12'h070,32);
        wait(in_l0 && gen==G-1); repeat(2) @(negedge clk);
        if (eq_done!==3'((1<<(G-2))-1)) $fatal(1,"missing cached EQ %b",eq_done);
        if (EXT) wr(12'h070,128);
        wr(12'h090,32+G);
        peer=TOGETHER;
        wr(12'h124,1);
        if (state!==(TOGETHER ? RC_EXIT : L0) || force_eq!==1 || rdata[0]!==1) $fatal(1,"Perform not armed");
        arm=1;
        if (!TOGETHER) begin
            repeat(8) @(negedge clk);
            if (!in_l0) $fatal(1,"spontaneous Recovery");
        end
        // The partner can withdraw its top rate in TS2. Leave the
        // command armed, then retry without another register write.
        if (LOWER) begin
            change_rate(1);
            if (!restored || gen!=G-1 || phase1 || force_eq!==1)
                $fatal(1,"lower counteroffer Gen%0d EQ=%b Perform=%b",gen,phase1,force_eq);
        end
        change_rate(0);
        if (gen!=G || !phase1 || rdata[0]!==0 || eq_status[4*(G-3)+:4]!==4'hf)
            $fatal(1,"cached-rate equalization");
        $display("PASS Perform on EP speed_change");
        $finish;
    end
    initial begin
        repeat(75000) @(posedge clk);
        $fatal(1,"timeout state=%0d Gen%0d EQ=%b",state,gen,eq_done);
    end
endmodule
