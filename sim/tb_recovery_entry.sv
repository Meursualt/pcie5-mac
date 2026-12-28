// RcvrLock can finish on TS2. RcvrCfg must then distinguish a new TS2
// from an EIOS or silence immediately following the last lock sequence.
module tb_recovery_entry #(parameter bit ROOT=1, EQ_REQUEST=0);
    import pcie_pkg::*;
    localparam int G=EQ_REQUEST ? 3 : 2;
    bit clk, rst_n, upgrade;
    bit [2:0] gen=1;
    bit [1:0] beat, fault;
    wire [5:0] state;
    wire [2:0] target_gen, eq_event;
    wire [3:0] request, run;
    wire detect, link_up, in_l0, stop_stream, tx_enable, clear_runs;
    wire [79:0] last_ts;
    wire ts2, link_pad, lane_pad, disable_pair;
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire width_pad=state==CFG_WIDTH_START || (ROOT && state==CFG_WIDTH_ACCEPT);
    wire peer_ts2=request==OS_TS2 || (state==RC_LOCK && gen==G) ||
                  (!ROOT && (state==CFG_LANE_WAIT || state==CFG_LANE_ACCEPT));
    wire [7:0] rate={upgrade && gen==1,1'b0,rate_mask(G[2:0]),1'b0};
    wire [31:0] fields=gen<3 ? {4{peer_ts2 ? TS2_ID : TS1_ID}} :
                       peer_ts2 ? 32'h45454580 : state==EQ1 ? 32'h000c2821 : 32'h80280023;
    wire [79:0] ts={fields,8'd0,rate,8'd32,16'd0,COM};
    wire finished=tx_enable && (beat==3 || (gen<3 && request==OS_DATA));
    wire cut=state==RC_CONFIG && gen==2 && fault!=0;
    wire eios=state==RC_WAIT || (cut && fault==1);
    wire [3:0] os_kind=eios ? OS_EIOS : peer_ts2 ? OS_TS2 : OS_TS1;
    wire os_valid=eios || (!cut && finished && (request==OS_TS1 || request==OS_TS2));
    always #5 clk=!clk;
    always @(posedge clk) begin
        gen<=target_gen;
        beat<=!tx_enable || finished ? 0 : beat+1'b1;
        if (gen==G) upgrade<=0;
    end
    pcie_ts_watch watch(
        .clk,.rst_n,.clear(clear_runs),.legacy(gen<3),.check_retimers(1'b0),.state,
        .os_valid,.inverted(1'b0),.pad_link(polling),.pad_lane(polling || width_pad),
        .os_kind,.ts,.keep(4'b0),.run,.ts2,.link_pad,.lane_pad,.disable_pair,.last(last_ts));
    pcie_ltssm #(.LANES(1),.MAX_GEN(G),.ROOT_PORT(ROOT)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed(G[2:0]),.retrain(ROOT && upgrade),
        .link_disable(1'b0),.hot_reset(1'b0),.dl_active(link_up),.recovery_req(!ROOT && upgrade),
        .received_dllp(1'b0),.disable_bypass(1'b1),.auto_speed_disable(1'b1),
        .extended_sync(1'b0),.force_eq(1'b0),.select_deemphasis(1'b0),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'b0),.tx_margin(3'b0),.loop_end(1'b0),
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),.pclk_rate(5'(gen-1)),.gen,
        .pipe_ready(1'b1),.detect_done(detect),.detected(1'b1),.rx_elec_idle(1'b0),
        .rx_valid(1'b1),.os_valid,.inverted(1'b0),.ts2,.link_pad,.lane_pad,.disable_pair,
        .os_kind,.os_tail(4'b0),.run,.idles(4'd8),.last_ts,.finished,.stream_paused(stop_stream),
        .packet_start(1'b0),.sent(request),.eq_accepted(1'b1),.setting_error(1'b0),
        .state,.target_gen,.detect,.tx_enable,.link_up,.in_l0,.clear_runs,.request,.stop_stream,.eq_event);
    initial begin
        if (EQ_REQUEST) begin
            int fresh, events, sent_after;
            repeat(3) @(negedge clk); rst_n=1;
            wait(in_l0); @(negedge clk); upgrade=1;
            wait(gen==3 && state==RC_CONFIG);
            while (!in_l0) begin
                @(negedge clk);
                if (|eq_event) begin
                    if (fresh!=8 || eq_event!=1) $fatal(1,"Gen3 EQ request after %0d fresh TS2",fresh);
                    events++;
                end
                if (state==RC_CONFIG) begin
                    if (fresh!=0 && finished && request==OS_TS2) sent_after++;
                    if (os_valid && os_kind==OS_TS2) fresh++;
                end
                if (state==RC_IDLE && (fresh<8 || sent_after<16))
                    $fatal(1,"early Gen3 Idle rx=%0d tx=%0d",fresh,sent_after);
            end
            if (events!=1 || gen!=3 || !link_up) $fatal(1,"Gen3 EQ request count %0d",events);
            $display("PASS RP Gen3 EQ request after eight new RcvrCfg TS2, rx=%0d tx=%0d",fresh,sent_after);
            $finish;
        end
        for (int f=1;f<=3;f++) begin
            rst_n=0; fault=0;
            repeat(3) @(negedge clk); rst_n=1;
            wait(in_l0); @(negedge clk); upgrade=1;
            wait(gen==2 && state==RC_CONFIG); @(negedge clk);
            // In the third case a fresh TS2 precedes EIOS by one beat.
            if (f==3) begin
                while (!os_valid) @(negedge clk);
                @(negedge clk);
            end
            fault=f==2 ? 2 : 1;
            repeat(f==2 ? 32 : 1) @(negedge clk);
            fault=0;
            if (state!==(f==3 ? RC_CONFIG : RC_EIOS))
                $fatal(1,"RP=%b case=%0d state=%0d after Gen2 RcvrLock TS2",ROOT,f,state);
            wait(in_l0); @(negedge clk);
            if (!link_up || gen!==(f==3 ? 2 : 1)) $fatal(1,"case=%0d final Gen%0d",f,gen);
        end
        $display("PASS RP=%b Gen2 lock by TS2, RcvrCfg EIOS, silence and fresh TS2",ROOT);
        $finish;
    end
    initial begin
        repeat(20000) @(negedge clk);
        $fatal(1,"timeout RP=%b state=%0d Gen%0d",ROOT,state,gen);
    end
endmodule
