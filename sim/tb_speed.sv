// A two-lane peer loses lane 0 only while negotiating a new rate.
// Its stale lane-0 capability advertises Gen1. Lane 1 changes its mind
// after four TS2s, then supplies the qualified data rate and preset.
module tb_speed #(
    parameter int START=1, TARGET=2,
    parameter bit EQ=0, PARTIAL_LOCK=0, REJECT=0, STRAY=0, DROP_PRECODE=0, LOWER_OFFER=0,
    parameter bit FIRST_LOWER=0, MIXED=0
);
    import pcie_pkg::*;
    bit clk, rst_n, retrain;
    bit [2:0] gen=1, target_speed=START==1 ? TARGET : START;
    wire [2:0] target_gen, proposed_gen;
    wire [5:0] state;
    wire [3:0] request;
    wire [7:0] rates;
    wire [1:0] tx_enable, bw_event;
    wire [5:0] rx_preset_gen;
    wire [14:0] trained[2];
    wire [15:0] lane_id;
    wire detect, in_l0, link_up, tx_precode;
    wire [4:0] pclk_rate=5'(gen-1);
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire pad=polling || state==CFG_WIDTH_START || state==CFG_WIDTH_ACCEPT;
    wire secondary=state==POLL_CONFIG || state==CFG_COMPLETE || state==RC_CONFIG;
    wire trial=gen==START && target_speed==TARGET && rates[7];
    wire measure=trial && state==RC_CONFIG;
    wire partial=!REJECT && (measure || (PARTIAL_LOCK && trial && state==RC_LOCK));
    bit [1:0] beat;
    int cycles, sets, first_eq, idle_exits, lock_cycles, next_exit=12;
    bit [1:0] event_seen;
    wire insert_exit=measure && START>1 && sets==next_exit;
    wire [3:0] sent=insert_exit ? OS_EIEOS : request;
    wire finished=|tx_enable && (beat==3 || (sent==OS_DATA && gen<=2));
    wire change=measure ? !REJECT && sets>=4 : rates[7];
    wire training=|tx_enable && (request==OS_TS1 || request==OS_TS2);
    wire stray=STRAY && measure && sets<4;
    wire late_lower=LOWER_OFFER && measure && sets>=32;
    wire mixed=MIXED && !EQ && measure && change;
    wire [1:0] visible=training ? (partial && !stray && !late_lower && !mixed ? 2'b10 : 2'b11) : 2'b00;
    wire drop=(DROP_PRECODE || LOWER_OFFER) && measure && sets>=16;
    wire [3:0] run=measure && !REJECT && sets<11 ? (sets<4 ? 4'(sets+1) : 4'(sets-3)) :
                   drop && sets<23 ? 4'(sets-15) : 8;
    wire [7:0] runs={visible[1] ? run : 4'd0, visible[0] ? run : 4'd0};
    wire [1:0] ec=state==EQ1 ? 1 : state==EQ2 || state==EQ3 ? 3 : 0;
    wire [7:0] hint=EQ && measure && change ?
                    (drop && LOWER_OFFER ? 8'ha0 : {7'h5c,TARGET==5 && !drop && !FIRST_LOWER}) : TS2_ID;
    wire [7:0] sym6=secondary ? (gen<=2 ? hint : 8'd0) : {6'd0,ec};
    wire [7:0] sym7=secondary && gen>2 ? hint : 0;
    wire [159:0] last_ts;
    for (genvar i=0;i<2;i++) begin : lane
        // A lower-numbered lane offers a slower EQ TS2 on the same
        // beat as lane 1 qualifies a standard TS2 for the full rate.
        wire slower=mixed && i==0;
        wire [4:0] offer=slower ? rate_mask(3'(TARGET-1)) :
                         partial && i==0 && !late_lower ? 5'b00001 :
                         (drop && LOWER_OFFER) || (FIRST_LOWER && measure) ? 5'b01111 :
                         REJECT && measure ? rate_mask(START) : 5'b11111;
        wire [7:0] peer_rate={change || (stray && i==0),i==1,offer,1'b0};
        assign last_ts[80*i+:80]={16'b0,slower && gen>2 ? 8'hb8 : sym7,
            slower && gen<=2 ? 8'hb8 : sym6,8'h40,peer_rate,8'd32,lane_id[8*i+:8],8'd0,COM};
        if (EQ) begin : initial_setting
            wire [30:0] eq;
            wire [17:0] taps;
            pcie_equalizer #(.ROOT_PORT(1)) tuner(
                .clk,.rst_n,.active(1'b1),.state,.gen,.proposed_gen,.pclk_rate,.tx_precode,
                .taps_ready(1'b1),.preset_gen(rx_preset_gen[3*i+:3]),.trained_presets(trained[i]),
                .ts(last_ts[80*i+:80]),.ts2(secondary),.tx_ts1(1'b0),.rx_ts1(1'b0),
                .run(runs[4*i+:4]),.select_deemphasis(1'b1),.test_preset(4'd4),
                .eval_done(1'b0),.eval_good(1'b0),.request_eq(1'b0),.preset_exchange(1'b1),
                .restore_eq(1'b0),.restart_eq(1'b0),.eq,.deemph(taps));
            always @(posedge clk) if (state==EQ1 && gen==TARGET &&
                (eq[6:3]!==(i ? 4'd7 : 4'd4) ||
                 taps!==(i ? {6'd8,6'd28,6'd4} : {6'd0,6'd40,6'd0})))
                $fatal(1,"lane %0d initial preset %d taps %h",i,eq[6:3],taps);
        end
    end
    always #5 clk=!clk;
    always @(posedge clk) begin
        cycles<=cycles+1; gen<=target_gen;
        beat<=!tx_enable || finished ? 0 : beat+1'b1;
        if (trial && state==RC_LOCK) lock_cycles<=lock_cycles+1;
        if (mixed && |rx_preset_gen) $fatal(1,"accepted a preset from the slower offer");
        if (measure && |rx_preset_gen && !first_eq) first_eq<=cycles;
        if (measure && finished) begin
            if (sent==OS_EIEOS) begin idle_exits<=idle_exits+1; next_exit<=next_exit+32; end
            else if (sent==OS_TS2) sets<=sets+1;
        end
        if (|bw_event && gen==TARGET) event_seen<=bw_event;
        if (cycles>1700000) $fatal(1,"speed timeout state=%0d gen=%0d tx=%0d",state,gen,sets);
    end
    wire stop_stream;
    pcie_ltssm #(.LANES(2),.ROOT_PORT(1)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed,.retrain,.link_disable(1'b0),.hot_reset(1'b0),
        .dl_active(link_up),.recovery_req(1'b0),.received_dllp(1'b0),.disable_bypass(1'b0),
        .auto_speed_disable(1'b0),.extended_sync(1'b0),.force_eq(1'b0),.select_deemphasis(1'b1),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'd0),.tx_margin(3'd0),.loop_end(2'd0),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),.clock_request(1'b0),.target_pclk(pclk_rate),
        .pclk_rate,.gen,
        .at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready(1'b1),.detect_done(detect),.detected(2'b11),.rx_elec_idle(2'b00),
        .rx_valid(2'b11),.os_valid(state==pcie_pkg::RC_WAIT ? 2'b11 : visible),.inverted(2'b00),
        .disable_pair(2'b0),.ts2({2{secondary}}),.link_pad({2{polling}}),.lane_pad({2{pad}}),
        .os_tail(8'b0),.os_kind({2{state==pcie_pkg::RC_WAIT ? pcie_pkg::OS_EIOS :
                  secondary ? pcie_pkg::OS_TS2 : pcie_pkg::OS_TS1}}),
        .run(runs),.idles(4'd8),.last_ts,.set_start(|tx_enable && beat==0),
        .finished,.stop_stream,.stream_paused(stop_stream),
        .packet_start(1'b0),.sent,.eq_accepted(2'b11),.setting_error(2'd0),
        .state,.target_gen,.proposed_gen,.detect,.tx_enable,.request,.rates,.lane_id,.rx_preset_gen,
        .link_up,.in_l0,.tx_precode,.bw_event);
    initial begin
        int elapsed, period;
        repeat(3) @(negedge clk); rst_n=1;
        if (START==2 && TARGET==5) begin
            // Negotiate bypass during Configuration before selecting a
            // temporary Gen2 rate for the first trip through Recovery.
            target_speed=5;
            wait(state==CFG_IDLE); @(negedge clk); target_speed=2;
        end
        if (START>1) begin
            wait(in_l0 && gen==START); @(negedge clk);
            target_speed=TARGET; retrain=1; @(negedge clk); retrain=0;
        end
        wait(measure); wait(!measure); @(negedge clk);
        if (PARTIAL_LOCK && lock_cycles!=1524001) $fatal(1,"partial lock %0d",lock_cycles);
        if (REJECT) begin
            if (state!=RC_IDLE || sets!=28 || idle_exits!=1) $fatal(1,"idle path %d sets=%0d",state,sets);
        end else begin
            if (state!=RC_EIOS) $fatal(1,"speed path %d",state);
            if (EQ) begin
                period=63500<<(START-1);
                elapsed=cycles-1-first_eq;
                if (!first_eq || elapsed<period || elapsed>period+8)
                    $fatal(1,"missed 1ms window %0d",elapsed);
            end else if (sets!=(START==1 ? 36 : START==2 ? 44 : 132))
                $fatal(1,"TS2 after speed request: %0d",sets);
        end
        wait(in_l0); @(negedge clk);
        if (!link_up || gen!=(FIRST_LOWER ? 4 : REJECT ? START : TARGET) ||
            (!FIRST_LOWER && !REJECT && event_seen!=2))
            $fatal(1,"negotiated G%0d event %b",gen,event_seen);
        if (FIRST_LOWER && (trained[1][11:4]!==8'hf7 || tx_precode || |event_seen))
            $fatal(1,"wrong fallback rate or preset cache %h",trained[1]);
        if (TARGET==5 && !FIRST_LOWER && tx_precode!==(EQ && (!DROP_PRECODE || LOWER_OFFER)))
            $fatal(1,"wrong final precode request");
        $display("PASS Recovery Gen%0d to Gen%0d: TS2=%0d, EIEOS=%0d, EQ=%b, rejected=%b, partial lock=%b",
                 START,gen,sets,idle_exits,EQ,REJECT,PARTIAL_LOCK);
        $finish;
    end
endmodule
