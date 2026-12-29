// Base 5.0 pp281,349,356. Delay the preceding write ACK independently
// on the two lanes and decode every transmitted Phase 2/3 response.
module tb_eq_time #(parameter int G=3, ACK_NS=96, W=32, LATE_ACK=0,
                    parameter bit ROOT=1, ACK_AT_EXIT=0);
    timeunit 1ps;
    timeprecision 1ps;
    import pcie_pkg::*;
    localparam int B=W/8, RATE=G+1-$clog2(B), PERIOD=16000>>RATE;
    localparam logic [17:0] P4={6'd0,6'd40,6'd0}, P6={6'd0,6'd35,6'd5},
        P7={6'd8,6'd28,6'd4}, FIR={6'd7,6'd30,6'd3};
    bit clk, rst_n;
    bit [5:0] state=DET_QUIET;
    bit [6:0] slot;
    bit [2:0] trial;
    wire idle=state==DET_QUIET || state==RC_SPEED;
    wire step=!idle && slot!=64;
    wire [1:0] ready, accepted;
    wire [3:0] sent, offset, headers;
    wire [2*W-1:0] data;
    wire [61:0] fields;
    wire start=step && offset==0 && sent==OS_TS1;
    always #(PERIOD/2) clk=!clk;
    always @(posedge clk) slot<=idle || slot==64 ? 0 : slot+1'b1;

    pcie_phy_tx #(.LANES(2),.PIPE_WIDTH(W)) tx(
        .clk,.rst_n,.state,.gen(G[2:0]),.step,.idle({2{idle}}),.request(pcie_pkg::OS_TS1),
        .force_exit(1'b0),.reset_interval(1'b0),.in_stream(1'b0),.stop_stream(1'b0),
        .stream_paused(1'b0),.link_id(8'd0),.lane_id(16'h0100),.n_fts(8'd16),
        .rates(8'h3e),.control(8'd0),.pad_link(2'b0),.pad_lane(2'b0),.eq(fields),
        .margin(30'd0),.test_preset(8'd0),.pattern_status(16'd0),.jitter(2'd0),
        .loop_noise(2'd0),.modified(1'b0),.sos(1'b0),.seed_index(6'o10),
        .disable_scramble(1'b0),.precode(1'b0),.stream_data({2*W{1'b0}}),.stream_k({2*B{1'b0}}),
        .sent,.block_offset(offset),.tx_data(data),.tx_header(headers));

    for (genvar i=0;i<2;i++) begin : lane
        // Lane 1 can delay P7 Write_ACK across P13 rejection and
        // either invalid FIR (1, sum 39) or the same legal P7 FIR (2).
        localparam bit LATE=LATE_ACK!=0 && i;
        localparam logic [3:0] PRESET=i ? 7 : 6;
        localparam logic [17:0] TARGET=i ? P7 : P6;
        localparam logic [22:0] FIRST={1'b0,PRESET,TARGET},
            SECOND=i ? {1'b1,4'd13,P7} : FIRST,
            THIRD=LATE ? (LATE_ACK==2 ? {1'b0,4'd13,P7} : {1'b1,4'd13,6'd7,6'd29,6'd3})
                       : {1'b0,i ? 4'd13 : 4'd6,FIR};
        wire [22:0] wanted=trial==1 ? FIRST : trial==2 ? SECOND : THIRD;
        wire [22:0] previous=trial==1 ? {1'b0,4'd4,P4} : trial==2 ? FIRST : SECOND;
        logic [79:0] source;
        always @* begin
            source=0;
            source[16]=i;
            source[49:48]=state==EQ1 ? 1 : state==EQ2 ? 2 : state==EQ3 ? 3 : 0;
            source[50]=trial!=0; // The requesting peer extends the PRBS.
            source[55]=trial==1 || trial==2;
            source[54:51]=trial==0 ? 4 : trial==3 ? 0 : wanted[21:18];
            if (state==EQ1) begin source[61:56]=40; source[69:64]=12; end
            else {source[77:72],source[69:64],source[61:56]}=trial==3 ? THIRD[17:0] : P4;
            source[79]=^source[78:48];
        end
        wire rx=step && offset==4'(16-(i ? 2 : 1)*B);
        wire [79:0] last;
        wire [3:0] run;
        wire ts2, eval_req, eval_reject, eval_good, eval_done;
        wire [17:0] taps;
        wire [11:0] peer_limits;
        pcie_ts_watch #(.PIPE_WIDTH(W)) watch(.clk,.rst_n,.clear(idle),.legacy(1'b0),.check_retimers(1'b0),
            .state,.os_valid(rx),.inverted(1'b0),.pad_link(1'b0),.pad_lane(1'b0),
            .os_kind(pcie_pkg::OS_TS1),.ts(source),.keep({B{1'b0}}),.run,.ts2,.last);
        pcie_equalizer #(.ROOT_PORT(ROOT)) tuner(
            .clk,.rst_n,.state,.active(1'b1),.gen(G[2:0]),.proposed_gen(G[2:0]),.preset_gen(3'b0),
            .pclk_rate(5'(RATE)),.tx_precode(1'b0),.select_deemphasis(1'b0),
            .test_preset(4'd4),.preset_taps(198'b0),.local_limits(12'b0),.taps_ready(ready[i]),
            .ts(last),.ts2,.run,.tx_ts1(start),.rx_ts1(rx),.eval_done,.eval_good,.eval_req,.eval_reject,
            .request_eq(1'b0),.preset_exchange(1'b0),.restore_eq(1'b0),.restart_eq(1'b0),
            .accepted(accepted[i]),.eq(fields[31*i+:31]),.deemph(taps),.peer_limits);
        // RP just wrote the partner's FS/LF. EP just ended RxEqEval.
        wire [7:0] m2p, reply;
        int stall=0;
        // Lane 0 can acknowledge on the first PCLK after committed data.
        wire early_ack=!i && LATE_ACK!=0 && trial==3;
        wire [7:0] p2m=early_ack ? (model.ack ? 8'h50 : 8'h00) :
                       stall==0 ? reply : stall==1 ? 8'h50 : 8'h00;
        pcie_pipe_bus bus(.clk,.rst_n,.phy_status(1'b0),.rate_ready(1'b1),
            .tx_eq_phase(ROOT ? state==pcie_pkg::EQ2 : state==pcie_pkg::EQ3),
            .gen(G[2:0]),.pclk_rate(5'(RATE)),.presets_ready(ready[i]),
            .m2p,.p2m,.deemph(taps),.peer_limits,.eval_req,.eval_reject,.eval_good,.eval_done,
            .eval_phase(ROOT ? state==pcie_pkg::EQ3 : state==pcie_pkg::EQ2),.polarity(1'b0),.align_blocks(1'b0),
            .elastic_reset(1'b0),.tx_margin(3'd0),.margin_control(12'd0));
        pipe_sideband model(.clk,.rst_n,.gen(G[2:0]),.link_up(1'b1),.m2p,.p2m(reply));
        time second_at, commit_at=0, ack_at=0;
        bit [2:0] last_trial;
        always @(posedge clk) begin
            if (stall>0) stall<=stall-1;
            if (trial!=last_trial) begin commit_at<=0; ack_at<=0; end
            if (model.phase==2 && model.commit) begin
                if (ROOT ? model.addr==12'h407 : model.addr==6 && m2p==0)
                    stall<=(i && !LATE ? 640 : ACK_NS)*1000/PERIOD;
                if (model.addr==12'h404 && trial!=0) begin
                    if (trial==2 || (LATE && trial==3) || commit_at!=0 || {m2p[5:0],model.taps[11:0]}!==wanted[17:0])
                        $fatal(1,"lane %0d unexpected FIR commit in trial %0d",i,trial);
                    if (LATE) stall<=4000000/PERIOD;
                    else if (trial==3 && i) stall<=96000/PERIOD;
                    commit_at<=$time;
                end
            end
            if (ack_at<commit_at && p2m==8'h50) ack_at<=$time;
            if (LATE && stall>0 && (m2p[7:4]==1 || m2p[7:4]==2))
                $fatal(1,"write before ACK");
            if (LATE && trial>=2 && (model.taps!==P7 || taps!==P7))
                $fatal(1,"unexpected P7 change");
        end
        wire [W-1:0] raw=data[W*i+:W], plain;
        wire [1:0] header=headers[2*i+:2];
        wire [79:0] received;
        wire valid;
        wire [3:0] kind;
        pcie_lane_codec #(.RX(1),.PIPE_WIDTH(W)) decode(
            .shortened('0),.clk,.rst_n,.idle,.step,.gen(G[2:0]),.seed_index(3'(i)),.disable_scramble(1'b0),
            .precode(1'b0),.start_block(|header),.header,.data_k({B{1'b0}}),.data_in(raw),
            .controls({{B{1'b0}},raw}),.clear_parity(idle),.skp_check(4'b0),.data_out(plain));
        pcie_os_rx #(.PIPE_WIDTH(W)) parse(.shortened('0),.extended(1'b0),.clk,.rst_n,.idle,.step,.symbol_error(1'b0),.gen(G[2:0]),
            .start_block(|header),.header,.data_in(plain),.raw,.data_k({B{1'b0}}),
            .ts(received),.os_valid(valid),.os_kind(kind));
        int arrivals=0;
        bit [1:0] fir_run;
        bit qualified, reported, check_tail, due, new_reply, score_fir;
        wire send_new=trial==last_trial && qualified && ready[i];
        logic [22:0] launched;
        always @(posedge clk) begin
            last_trial<=trial;
            if (trial!=last_trial) begin arrivals<=0; qualified<=0; reported<=0; end
            else begin
                if (rx) arrivals<=arrivals+1;
                if (rx && arrivals==1) second_at<=$time;
                qualified<=arrivals>=2;
            end
            if (start) begin
                check_tail<=trial!=0;
                score_fir<=LATE && trial==3 && trial==last_trial && qualified && $time-second_at>=1us;
                new_reply<=send_new;
                launched<=send_new ? wanted : previous;
                if ((trial==1 || (trial==3 && !LATE)) && send_new && !new_reply) begin
                    // The 500 ns bound applies to the pins, not the reply.
                    if (commit_at<=second_at || $time-commit_at<256ns ||
                        (LATE ? stall<=1 : ack_at<=commit_at) ||
                        (early_ack && ack_at-commit_at!=PERIOD) ||
                        (trial==3 && i && ack_at-commit_at!=96ns) ||
                        (trial==1 && i && !LATE ? commit_at-second_at<=500ns : commit_at-second_at+256ns>500ns))
                        $fatal(1,"lane %0d trial %0d missing intended response window",i,trial);
                    if (!LATE) $display("trial%0d lane%0d from second TS1: commit %0t ps, ACK %0t ps, response %0t ps",
                                        trial,i,commit_at-second_at,ack_at-second_at,$time-second_at);
                end
            end
            due<=step && offset==4'(16-B) && sent==OS_TS1 && check_tail;
            // Base pp350,354. After 500 ns + 500 ns RTT a FIR requester
            // compares coefficients and Reject, irrespective of the preset.
            if (score_fir && due && stall>1 && fir_run<2)
                fir_run<={received[78],received[77:72],received[69:64],received[61:56]}==
                          {THIRD[22],THIRD[17:0]} ? fir_run+1'b1 : 0;
            if (due && (!valid || kind!=OS_TS1 ||
                {received[78],received[54:51],received[77:72],received[69:64],received[61:56]}!==launched))
                $fatal(1,"lane%0d trial %0d premature or mixed TS1 expected %h got %h",
                       i,trial,launched,received[79:48]);
            if (due && new_reply && trial==last_trial && !reported) begin
                if (LATE) begin
                    if (stall<=1) $fatal(1,"missing reply before ACK");
                    $display("trial%0d lane1 Reject=%b P%0d FIR=%h with %0d ps until ACK",
                             trial,received[78],received[54:51],launched[17:0],(stall-1)*PERIOD);
                end
                reported<=1;
            end
        end
    end
    time phase_ack;
    initial begin
        repeat(3) @(negedge clk); rst_n=1; state=RC_SPEED;
        wait(&ready); @(negedge clk); state=EQ1;
        repeat(48/B) @(negedge clk);
        if (!ROOT) begin state=EQ2; wait(&accepted); end
        do @(negedge clk); while (!start);
        state=ROOT ? EQ2 : EQ3;
        for (int k=1;k<=3;k++) begin
            trial=3'(k);
            #1200ns;
            do @(negedge clk); while (!start);
            if (!(&ready) || !lane[0].reported || !lane[1].reported)
                $fatal(1,"trial %0d not complete",k);
        end
        if (LATE_ACK!=0) begin
            if (lane[1].fir_run!=2 || lane[1].stall<=1) $fatal(1,"missing peer FIR pair before ACK");
            if (ACK_AT_EXIT) begin
                // The registered phase changes on the same edge that consumes ACK.
                wait(lane[1].stall==1);
                @(posedge clk);
                if (lane[1].p2m!==8'h50 || !ready[1]) $fatal(1,"missing ACK at exit");
                #1ps; trial=0; state=ROOT ? EQ3 : RC_LOCK;
                @(negedge clk);
                if (!ready[1] || lane[1].bus.waiting) $fatal(1,"settled taps lost at exit");
                $display("lane1 settled FIR retained on simultaneous phase exit and ACK");
            end else begin
                // A pending write after phase exit still requires ACK and setup.
                trial=0; state=ROOT ? EQ3 : RC_LOCK;
                do begin
                    @(posedge clk);
                    if (ready[1]) $fatal(1,"handover before ACK");
                end while (lane[1].stall!=1);
                phase_ack=$time;
                wait(ready[1]);
                if ($time-phase_ack<256ns) $fatal(1,"missing post-ACK delay");
                $display("lane1 outside response phase: ACK to ready %0t ps",$time-phase_ack);
            end
        end
        $display("PASS RP=%b Gen%0d x2 W%0d late_ACK=%0d phase response, same preset, rejection and FIR",ROOT,G,W,LATE_ACK);
        $finish;
    end
    initial #12us $fatal(1,"stalled Gen%0d state %0d",G,state);
endmodule
