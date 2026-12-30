module tb_link #(
    parameter int N=1, W=32, MAX_GEN=5, PEER_GEN=5, FLOOR=62500,
    parameter bit REVERSE=0, TRACE=0, BYPASS=0, parameter int SILENCE=0, ABORT_PM=0, HOT=0, DISABLE=0,
    parameter int BEACON=0, PCLK_GEN1_KHZ=0, PCLK_GEN2_KHZ=0, FIR_ACK=0, RX_DELAY=0,
    parameter bit GEN2_LEVEL=0, parameter int RX_PM=0
);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    localparam int D=N*W, B=D/8;
    bit shared_clk, rst_n, wake, retrain, unplug_rx, sleep_req, pm_abort, hot_reset, link_disable;
    bit [1:0] hot_done;
    time hot_idle_at[2];
    bit stuck_busy;
    localparam bit LOCAL_CLOCK=GEN2_LEVEL || ABORT_PM==2 || HOT==5 || BEACON!=0 || FIR_ACK!=0;
    // FIR_ACK=-1 holds both 404h ACKs past Speed and 12 ms of Detect.Quiet.
    localparam bit FIR_TIMEOUT=FIR_ACK<0;
    wire [1:0] fir_pass;
    bit leave_l2;
    wire [1:0] stop_ok;
    if (!LOCAL_CLOCK) always #(HOT>=3 ? 8 : 5) shared_clk=!shared_clk;
    wire clk=port[0].pclk;
    bit advance_skp;
    bit [1:0] edited;
    always @(posedge clk) edited<={edited[0],advance_skp};
    logic [2:0] target;
    wire reselect=GEN2_LEVEL && target==3;
    wire [N-1:0] detect[2], tx_idle[2], tx_valid[2], tx_start[2], eval_req[2];
    wire [D-1:0] tx_data[2], dout[2];
    wire [B-1:0] tx_k[2], kout[2];
    wire [N*2-1:0] tx_header[2];
    wire [3:0] rate[2], power[2];
    wire [5:0] state[2];
    wire [2:0] gen[2], eq_done[2];
    wire [4:0] width[2];
    wire [1:0] link_up, l0, tx_take, tx_last, pause_req, data_valid, rx_error, reversed, precoded;
    logic [D-1:0] drive[2];
    localparam int COMMON=MAX_GEN<PEER_GEN ? MAX_GEN : PEER_GEN;
    localparam bit DROP_MARKER=SILENCE==2 && COMMON>=3 && N>1;
    int cycles=0, last_change=0;
    bit [4:0] entered[2];
    bit [1:0] extended;
    for (genvar p=0;p<2;p++) begin : port
        localparam int R=1-p;
        wire [N-1:0] phy_status, rx_valid, rx_data_valid, rx_start, rx_idle, eval_done;
        wire [N-1:0] pclk_change_ok, pclk_change_ack;
        wire [4:0] pclk_rate;
        wire clock_request, got_eios;
        logic clock_switched;
        bit pclk;
        if (LOCAL_CLOCK) begin
            pipe_test_clock divider(.rst_n,.clock_request,.pclk_rate,
                .timer_pclk(dut.timer_pclk),.pclk,.clock_switched);
        end else begin
            assign pclk=shared_clk;
            always @(posedge pclk) clock_switched<=clock_request;
        end
        wire [N*3-1:0] rx_status;
        wire [N-1:0] lane_error;
        wire stream_error;
        wire [D-1:0] rx_data;
        wire [B-1:0] rx_k;
        wire [N*2-1:0] rx_header;
        // Higher rates can report idle before the last EIOS symbols.
        bit [1:0] idle_glitch;
        always @(posedge pclk)
            if (state[p]!=DISABLED) idle_glitch<=0;
            else if (DISABLE==6 && p==1 && got_eios) idle_glitch<=1;
            else if (idle_glitch!=0) idle_glitch<=idle_glitch+1'b1;
        wire early_idle=(DISABLE==4 && p==0 && state[p]==DISABLED && &tx_idle[p]) || idle_glitch==1;
        wire late_idle=(DISABLE==5 && state[p]==DISABLED && gen[p]>1) || idle_glitch==2;
        wire one_busy=(DISABLE==7 || DISABLE==8) && p==1 && state[p]==DISABLED && gen[p]==1;
        wire drop_eios=DISABLE==8 && p==1 && state[p]==DISABLED;
        wire missing=p==0 && ((unplug_rx && SILENCE==1) || (HOT==2 && state[p]==HOT_RESET));
        wire [N-1:0] sensed_idle=missing || early_idle ? '1 : late_idle ? '0 : rx_idle & ~N'(one_busy);
        // Remove only the final physical lane's SKP words in an idle
        // data stream. Keep its valid indication and all other lanes.
        localparam int PIN=N-1;
        wire mask_skip=p==0 && SILENCE==2 && unplug_rx && l0[p];
        wire [7:0] first=rx_data[W*PIN+:8];
        logic skip_body;
        wire block_skp=rx_start[PIN] ?
            rx_header[2*PIN+:2]==HDR_OS && first==skp_id(gen[p]) : skip_body;
        wire legacy_skp=rx_k[PIN*(W/8)] && (first==COM || first==SKP);
        wire hide=mask_skip && (gen[p]<3 ? legacy_skp : block_skp);
        always @(posedge pclk)
            if (!mask_skip) skip_body<=0;
            else if (rx_data_valid[PIN]) skip_body<=block_skp;
        // Rate changes can precede PCLK handover. Keep carrier visible
        // while discarding words sampled at a different clock frequency.
        wire aligned=!LOCAL_CLOCK || dut.timer_pclk==port[R].dut.timer_pclk;
        wire [N-1:0] lock, valid;
        wire [D-1:0] payload;
        wire [B-1:0] keys;
        pipe_channel #(.N(N),.W(W),.REVERSE(REVERSE)) channel(
            .clk(pclk),.rst_n,.wake(wake || (p==0 && stuck_busy)),.present({N{1'b1}}),.local_rate(rate[p]),.local_power(power[p]),
            .pclk_rate,.pclk_change_ok,.pclk_change_ack,
            .remote_rate(rate[R]),.remote_power(power[R]),.detect(detect[p]),
            .tx_idle(tx_idle[R]),.tx_valid(aligned ? tx_valid[R] : '0),.tx_start(aligned ? tx_start[R] : '0),
            .tx_header(tx_header[R]),.tx_data(tx_data[R]),.tx_k(tx_k[R]),.eval_req(eval_req[p]),
            .phy_status,.rx_valid(lock),.rx_data_valid(valid),.rx_start,.rx_idle,.eval_done,.rx_status,
            .rx_data(payload),.rx_k(keys),.rx_header);

        // PIPE 5.1 9.4. Delay the decoded Gen1 symbols and their qualifiers
        // together. Carrier and PhyStatus still follow the physical channel.
        wire [N-1:0] idle_in;
        if (RX_DELAY>0) begin : buffered
            bit [D+B+2*N-1:0] q[RX_DELAY];
            bit [N-1:0] idle_meta, idle_sync;
            always @(posedge pclk) begin
                q[0]<={lock,valid,payload,keys};
                for (int t=1;t<RX_DELAY;t++) q[t]<=q[t-1];
                idle_meta<=sensed_idle;
                idle_sync<=idle_meta;
            end
            assign {rx_valid,rx_data_valid,rx_data,rx_k}=q[RX_DELAY-1];
            assign idle_in=idle_sync;
            for (genvar i=0;i<N;i++) begin : lane
                int count;
                initial begin
                    wait(sleep_req);
                    do begin
                        @(posedge pclk);
                        if (rx_valid[i] && rx_data_valid[i])
                            for (int j=i*W/8;j<(i+1)*W/8;j++) begin
                                if (count==0 && !(idle_in[i] && rx_k[j])) continue;
                                if (!idle_in[i] || {rx_k[j],rx_data[8*j+:8]}!=={1'b1,count==0 ? COM : IDL})
                                    $fatal(1,"%m bad buffered EIOS byte %0d",count);
                                count++;
                            end
                    end while (!stop_ok[p]);
                    if (count!=4) $fatal(1,"%m buffered EIOS bytes %0d",count);
                end
            end
        end else if (RX_PM && p==1) begin : adjust
            // Move the next scheduled SKP one idle symbol earlier and
            // extend it by one SKP at a retimer. Odd lanes lag by a word.
            assign {rx_valid,rx_data_valid,idle_in}={lock,valid,sensed_idle};
            for (genvar i=0;i<N;i++) begin : lane
                wire head=i%2 ? edited[0] : advance_skp;
                wire rest=edited[i%2];
                wire [31:0] word=payload[32*i+:32];
                wire [3:0] k=keys[4*i+:4];
                assign rx_data[32*i+:32]=head ? {COM,word[23:0]} : rest ? {4{SKP}} : word;
                assign rx_k[4*i+:4]=head ? 4'h8 : k;
                always @(posedge pclk) if (head || rest)
                    if (!lock[i] || !valid[i] || (head ? k!==0 : {k,word}!=={4'hf,SKP,SKP,SKP,COM}))
                        $fatal(1,"%m missing idle/SKP pair");
            end
        end else begin
            assign {rx_valid,rx_data_valid,rx_data,rx_k}={lock,valid,payload,keys};
            assign idle_in=sensed_idle;
        end

        wire [N-1:0] presets_ready;
        // Base 5.0 4.2.6.4.3-4. The RP requests Gen3 from a Gen2 EP.
        // Both ports revisit Speed and select -6 dB without changing Rate.
        if (GEN2_LEVEL) begin : level
            bit in_speed, resumed, peer_ts2, full_set, idle_sampled;
            wire [N-1:0] arriving_ts2, first_word, last_word;
            wire transfer=tx_valid[p]==='1;
            wire idle_pins=tx_idle[p]==='1;
            wire eios_word=tx_k[p]==='1 && tx_data[p]==={N{IDL,IDL,IDL,COM}};
            wire exit_word=tx_k[p]==='1 && tx_data[p]==={N{EIE,EIE,EIE,COM}};
            int responses, eios;
            realtime idle_at;
            wire restart=idle_sampled && !resumed && transfer && !idle_pins;
            assign fir_pass[p]=resumed;
            always @(posedge pclk) if (reselect) begin
                if (link_up[p]!==1'b1 || rate[p]!==4'd1 || width[p]!==5'(N) || pclk_rate!==5'd2 ||
                    clock_request!==1'b0 || dut.bw_event!=='0) $fatal(1,"%m changed link during Gen2 retrain");
                if (state[p]==RC_SPEED) in_speed<=1;
                if (idle_at==0 && &tx_idle[p] && &tx_idle[R]) idle_at=$realtime;
                // EIOSQ is two consecutive valid COM/IDL/IDL/IDL words
                // on every pin, followed by idle on the next valid slot.
                if (!resumed) begin
                    if (tx_valid[p]!=={N{transfer}} || tx_idle[p]!=={N{idle_pins}} ||
                        (!transfer && idle_pins!=idle_sampled)) $fatal(1,"%m invalid PIPE idle edge");
                    if (transfer && !idle_sampled) begin
                        if (idle_pins) begin
                            if (eios!=2) $fatal(1,"%m EIOS count %0d",eios);
                            idle_sampled<=1;
                        end else if (eios_word) eios++;
                        else if (eios!=0) $fatal(1,"%m interrupted EIOSQ");
                    end
                end
                if (!in_speed) begin
                    if (|arriving_ts2) peer_ts2<=1;
                    if (&first_word) full_set<=peer_ts2 || |arriving_ts2;
                    if (transfer && !idle_pins && exit_word) responses=0;
                    if (&last_word && full_set) responses++;
                end
                if (restart) begin
                    if (!in_speed || !exit_word ||
                        responses<32 || idle_at==0 ||
                        $realtime-idle_at<800ns || $realtime-idle_at>1ms)
                        $fatal(1,"%m TS2=%0d EIOS=%0d idle=%.1f ns",responses,eios,$realtime-idle_at);
                    resumed<=1;
                    $display("%m Gen2 TS2=%0d EIOS=%0d idle=%.1f ns",responses,eios,$realtime-idle_at);
                end
            end
            for (genvar i=0;i<N;i++) begin : lane
                wire [7:0] m2p, p2m;
                pcie_pipe_bus bus(.clk(pclk),.rst_n,.phy_status(phy_status[i]),.m2p,.p2m,
                    .gen(gen[p]),.rate_ready(dut.rate_ready),.pclk_rate(dut.timer_pclk),
                    .presets_ready(presets_ready[i]),.deemph(dut.tx_deemph[18*i+:18]),
                    .peer_limits(dut.peer_limits[12*i+:12]),.align_blocks(dut.block_align_control[i]),
                    .polarity(dut.rx_polarity[i]),.tx_eq_phase(1'b0),.eval_phase(1'b0),
                    .eval_req(1'b0),.eval_reject(1'b0),.elastic_reset(1'b0),.tx_margin(3'b0),.margin_control(12'b0));
                pipe_sideband #(.PIN(i)) model(.clk(pclk),.rst_n,.gen(gen[p]),.link_up(link_up[p]),.m2p,.p2m);
                assign arriving_ts2[i]=state[p]==RC_CONFIG && dut.active[i] &&
                    dut.os_valid[i] && dut.os_kind[4*i+:4]==OS_TS2;
                wire [31:0] word=tx_data[p][i*W+:W];
                wire [3:0] keys=tx_k[p][i*(W/8)+:W/8];
                bit [1:0] part, announced;
                int writes;
                realtime ack_at;
                wire sample=state[p]==RC_CONFIG && transfer && !idle_pins &&
                            (gen[p]==1 || (reselect && !in_speed));
                assign first_word[i]=sample && {keys,word[7:0]}==={4'h1,COM};
                assign last_word[i]=sample && part==3;
                always @(posedge pclk) begin
                    // Count only complete TS2s on all pins. The RP advertises
                    // the level in Symbol 4, independently of the EP default.
                    if (sample) begin
                        if (part!=0) begin
                            if (keys!==0 || (part==1 ? {word[31:16],word[7]}!=={TS2_ID,TS2_ID,1'b1} ||
                                (p==0 && word[6]!==!reselect) : word!=={4{TS2_ID}}))
                                $fatal(1,"%m TS2 word %h",word);
                            if (part==3) announced[reselect]<=1;
                            part<=part+1'b1;
                        end else if (first_word[i]) part<=1;
                    end
                    if (l0[p] && gen[p]==2 && !announced[resumed]) $fatal(1,"%m missing TS2");
                    if (l0[p] && gen[p]==2 && (model.taps!==18'(!resumed) || dut.gen2_deemphasis!==!resumed))
                        $fatal(1,"%m Gen2 status or taps %h",model.taps);
                    if (reselect && model.phase==2 && model.addr>=12'h402 && model.addr<=12'h404) begin
                        if (model.addr!=12'h402+writes || model.commit!=(writes==2) || m2p!==0)
                            $fatal(1,"%m de-emphasis write %h=%h",model.addr,m2p);
                        writes++;
                    end
                    if (writes==3 && p2m==8'h50 && ack_at==0) ack_at=$realtime;
                    if (restart && (writes!=3 || ack_at==0 || $realtime-ack_at<128ns ||
                                    presets_ready[i]!==1'b1 || model.taps!==0))
                        $fatal(1,"%m restart before Gen2 taps settled");
                end
            end
        end else if (FIR_TIMEOUT || (FIR_ACK>0 && p==1)) begin : fir
            // Hold the last lane's BlockAlignControl and FIR write ACKs
            // on the second visit to the trained rate.
            wire [7:0] m2p, reply;
            int stall=0;
            wire [7:0] p2m=stall==0 ? reply : stall==1 ? 8'h50 : 8'h00;
            wire [17:0] taps=dut.tx_deemph[18*PIN+:18];
            wire settled;
            assign presets_ready={settled,{N-1{1'b1}}};
            pcie_pipe_bus bus(.clk(pclk),.rst_n,.phy_status(phy_status[PIN]),.m2p,.p2m,
                .tx_eq_phase(p==0 ? state[p]==EQ2 : state[p]==EQ3),
                .gen(gen[p]),.rate_ready(dut.rate_ready),.pclk_rate(dut.timer_pclk),.presets_ready(settled),
                .deemph(taps),.peer_limits(dut.peer_limits[12*PIN+:12]),
                .align_blocks(dut.block_align_control[PIN]),.polarity(dut.rx_polarity[PIN]),
                .eval_req(1'b0),.eval_reject(1'b0),.eval_phase(1'b0),
                .elastic_reset(1'b0),.tx_margin(3'b0),.margin_control(12'b0));
            pipe_sideband model(.clk(pclk),.rst_n,.gen(gen[p]),.link_up(link_up[p]),.m2p,.p2m(reply));
            bit [17:0] committed=1;
            bit idle=1, fir_ack, delayed, expired, resumed, in_speed;
            realtime at_commit, at_request, at_ack, speed_at, detect_at;
            assign fir_pass[p]=resumed;
            always @(posedge pclk) begin
                idle<=tx_idle[p][PIN];
                in_speed<=state[p]==RC_SPEED;
                if (state[p]==RC_SPEED && !in_speed) speed_at<=$realtime;
                if (stall>0) begin
                    stall<=stall-1;
                    if (m2p!=0) $fatal(1,"write before previous ACK");
                    if (stall==1 && fir_ack) at_ack<=$realtime;
                end
                if (FIR_TIMEOUT && delayed && !expired) begin
                    if (!(&tx_idle[p])) $fatal(1,"p%0d TX before FIR timeout",p);
                    if (state[p]==DET_QUIET) begin
                        if (stall!=-1 || $realtime-speed_at<979.9us || $realtime-speed_at>980.1us)
                            $fatal(1,"p%0d Speed timeout %.3f ns",p,$realtime-speed_at);
                        $display("p%0d Speed to Detect %.3f ns with FIR ACK pending",p,$realtime-speed_at);
                        expired<=1;
                        detect_at<=$realtime;
                    end
                end
                if (expired && !resumed) begin
                    if (stall<0 && state[p]!=DET_QUIET)
                        $fatal(1,"p%0d left Detect.Quiet with FIR ACK pending",p);
                    if (stall<0 && $realtime-detect_at>=12400us) begin
                        if (gen[p]!=1 || committed==1) $fatal(1,"missing pending Gen1 FIR");
                        stall<=1;
                    end
                    if (!(&tx_idle[p])) begin
                        if (state[p]!=POLL_ACTIVE || dut.sent!=OS_TS1 || gen[p]!=1 ||
                            committed!==1 || !settled || stall!=0)
                            $fatal(1,"p%0d TX in state %0d with FIR %h after %.3f ns",
                                   p,state[p],committed,$realtime-detect_at);
                        $display("p%0d Detect to ACK %.3f ns, Gen1 FIR commit to TS1 %.3f ns",
                                 p,at_ack-detect_at,$realtime-at_commit);
                        resumed<=1;
                    end
                end
                if (model.phase==2 && model.commit) begin
                    if (model.addr==8 && m2p[0] && state[p]==RC_SPEED && gen[p]==COMMON &&
                        entered[p][COMMON-1] && !delayed) begin
                        if (!FIR_TIMEOUT) stall<=FIR_ACK;
                        delayed<=1;
                        at_request<=$realtime;
                    end
                    if (model.addr==12'h404) begin
                        committed<={m2p[5:0],model.taps[11:0]};
                        at_commit<=$realtime;
                        if (delayed && !fir_ack) begin
                            stall<=FIR_TIMEOUT ? -1 : FIR_ACK;
                            fir_ack<=1;
                        end
                    end
                end
                if (link_up[p] && idle && !tx_idle[p][PIN]) begin
                    if (committed!==taps || (gen[p]>=3 && $realtime-at_commit<256ns))
                        $fatal(1,"Gen%0d TX before FIR ready: committed=%h expected=%h",gen[p],committed,taps);
                    if (delayed && !FIR_TIMEOUT) begin
                        if (at_ack<=at_commit || $realtime-at_ack<256ns)
                            $fatal(1,"TX before FIR ACK and settling");
                        $display("Align to FIR commit %.3f ns, commit to ACK %.3f ns, ACK to TX %.3f ns",
                                 at_commit-at_request,at_ack-at_commit,$realtime-at_ack);
                        resumed<=1;
                    end
                end
            end
        end else begin : direct
            assign presets_ready='1;
            assign fir_pass[p]=1;
        end
        pcie_phy #(.LANES(N),.PIPE_WIDTH(W),.MAX_GEN(p==0 ? MAX_GEN : PEER_GEN),
            .ASYNC_DETECT(BEACON!=0),.PCLK_GEN1_KHZ(PCLK_GEN1_KHZ),.PCLK_GEN2_KHZ(PCLK_GEN2_KHZ),
            .PCLK_MIN_KHZ(FLOOR),.ROOT_PORT(p==0),.REQUEST_PRECODE(1)) dut(
            .clk(pclk),.rst_n,.enable(1'b1),.presets_ready,.target_speed(target),.retrain(retrain && p==0),
            .link_disable(p==0 && link_disable),.hot_reset(p==0 && hot_reset),.dl_active(&link_up),.received_dllp(1'b0),.recovery_req(p && pm_abort),
            .framing_lane({N{1'b0}}),.framing_error(1'b0),
            .disable_bypass(!BYPASS),.auto_speed_disable(1'b0),.extended_sync(1'b0),
            .force_eq(1'b0),.select_deemphasis(GEN2_LEVEL && (p==0 ? !reselect : reselect)),
            .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
            .compliance_preset(4'd0),.tx_margin(3'd0),
            .got_eios,.enter_sleep(p ? sleep_req : (ABORT_PM==2 || BEACON!=0) && got_eios),
            .enter_l2(BEACON!=0),.wake_link(leave_l2 && BEACON==(p ? 1 : 2)),.pclk_stop_ok(stop_ok[p]),
            .phy_status,.rx_valid(missing ? {N{1'b0}} : rx_valid),
            .rx_data_valid(rx_data_valid & ~(N'(hide)<<PIN) & ~N'(drop_eios)),
            .rx_start_block(rx_start),.rx_elec_idle(idle_in),
            .pclk_rate,.pclk_change_ok,.pclk_change_ack,.clock_request,.clock_switched,
            .rx_header,.rx_data,.rx_k,.rx_status(p==1 && edited[0] ? (3*N)'(7) : rx_status),
            .lane_error,.stream_error,.tx_data(tx_data[p]),.tx_k(tx_k[p]),
            .tx_header(tx_header[p]),.tx_detect_rx(detect[p]),.tx_elec_idle(tx_idle[p]),
            .tx_data_valid(tx_valid[p]),.tx_start_block(tx_start[p]),.power_down(power[p]),.rate(rate[p]),
            .eval_req(eval_req[p]),.eval_done,.eval_good({N{1'b1}}),.tx_margin_cmd({15*N{1'b0}}),
            .data_in(drive[p]),.k_in({B{1'b0}}),
            .stream_paused(pause_req[p] && tx_last[p] && tx_take[p]),
            .tx_take(tx_take[p]),.tx_last(tx_last[p]),.pause_req(pause_req[p]),
            .data_out(dout[p]),.k_out(kout[p]),.data_valid(data_valid[p]),.rx_error(rx_error[p]),
            .state(state[p]),.gen(gen[p]),.link_width(width[p]),.link_up(link_up[p]),.in_l0(l0[p]),
            .eq_done(eq_done[p]),.reversed(reversed[p]),.tx_precode(precoded[p]));
        // With a directed RP wake only the EP sees a continuous carrier.
        // With an EP Beacon both ports must detect without entering P1.
        if (BEACON==2 && p==0) begin : check_local
            initial begin
                wait(&stop_ok);
                wait(|detect[p]);
                if (gen[p]!=1 || power[p]!=2 || !(&rx_idle) || !(&tx_idle[p]))
                    $fatal(1,"RP did not probe the idle link in P1");
            end
        end else if (BEACON!=0) begin : check_wake
            realtime quiet_at;
            bit [N-1:0] answered;
            initial begin
                wait(&stop_ok);
                wait(state[p]==DET_QUIET);
                quiet_at=$realtime;
                do begin
                    @(posedge pclk);
                    if (power[p]==2 || link_up[p] || stop_ok[p] || &rx_idle || !(&tx_idle[p]))
                        $fatal(1,"%m invalid Detect with carrier, power %0d RX idle %h",power[p],rx_idle);
                    if (COMMON>1 && state[p]!=DET_QUIET && $realtime-quiet_at<1016us)
                        $fatal(1,"%m short Gen1 return");
                end while (!(|detect[p]));
                if ($realtime-quiet_at>(COMMON>1 ? 1016us : 0)+512ns)
                    $fatal(1,"%m missed carrier after %.3f ns",$realtime-quiet_at);
                // PIPE 5.1 8.9. Hold the request and each positive result
                // through the last lane, then wait for PhyStatus to drop.
                while (|detect[p]) begin
                    if (state[p]!=DET_ACTIVE || gen[p]!=1 || power[p]!=3 || !(&detect[p]) ||
                        !(&tx_idle[p]) || &rx_idle || |(answered & ~phy_status))
                        $fatal(1,"%m P2 detection interrupted");
                    for (int i=0;i<N;i++)
                        if (phy_status[i] && rx_status[3*i+:3]!==3'b011)
                            $fatal(1,"%m lane %0d RxStatus",i);
                    answered|=phy_status;
                    @(posedge pclk);
                end
                if (!(&answered) || power[p]!=3 || !(|phy_status)) $fatal(1,"%m early TxDetectRx or PhyStatus withdrawal");
                while (|phy_status) begin
                    if (|detect[p] || power[p]!=3 || gen[p]!=1) $fatal(1,"%m early P2 exit");
                    @(posedge pclk);
                end
                while (&tx_idle[p]) begin
                    if (|detect[p] || power[p]==2) $fatal(1,"%m repeated detection");
                    @(posedge pclk);
                end
                if (state[p]!=POLL_ACTIVE || power[p]!=0 || gen[p]!=1 || |tx_idle[p] || !(&tx_valid[p]) ||
                    dut.sent!=OS_TS1 || tx_data[p][7:0]!=COM || !tx_k[p][0])
                    $fatal(1,"%m missing initial Polling TS1");
                $display("%m Detect.Quiet to first TS1 %.3f ns",$realtime-quiet_at);
            end
        end
        if (DISABLE!=0) begin : check_disable
            logic [3:0] prev_power;
            logic [N-1:0] prev_rx_idle, prev_tx_idle;
            always @(posedge pclk) begin
                if (rst_n && power[p]==2 && prev_power==0) begin
                    $display("%m P1 cycle=%0d RX_idle=%h TX_idle=%h state=%0d peer=%0d",cycles,
                             prev_rx_idle,prev_tx_idle,state[p],state[R]);
                    if (gen[p]!=1 || !(&prev_rx_idle && &prev_tx_idle)) $fatal(1,"%m P1 before idle");
                end
                prev_rx_idle<=rx_idle;
                prev_tx_idle<=tx_idle[p];
                prev_power<=power[p];
            end
        end
        if (HOT!=0) begin : check_reset
            localparam int BYTES=W/8;
            int symbols, elapsed;
            realtime last_pair;
            bit last_ts1, started;
            always @(posedge pclk) begin
                if (state[p]==HOT_RESET) begin
                    started=1;
                    if (dut.training.reset_pair && p==1) begin
                        elapsed=0;
                        last_pair=$realtime;
                    end
                    else elapsed++;
                    if (gen[p]!=COMMON || power[p]!=0 || |tx_idle[p] || link_up[p])
                        $fatal(1,"%m changed link before EIOSQ");
                    if (&tx_valid[p]) begin
                        if (dut.sent==OS_EIOS) begin
                            if (HOT==5 && p==1 && symbols==0) begin
                                if (last_pair==0 || $realtime-last_pair<2032us || $realtime-last_pair>2032us+128ns)
                                    $fatal(1,"EP Hot Reset TS1 duration %.3f ns",$realtime-last_pair);
                                $display("EP Gen%0d last Hot Reset pair to EIOS %.3f ns",COMMON,$realtime-last_pair);
                            end
                            if (!last_ts1 || ((p==1 || HOT==2) && elapsed<(125000<<pclk_rate)))
                                $fatal(1,"%m early EIOSQ");
                            for (int i=0;i<N;i++) begin
                                if (COMMON<3) begin
                                    if (!(&tx_k[p][i*BYTES+:BYTES]) ||
                                        tx_data[p][i*W+:W]!==W'(32'h7c7c7cbc>>(8*(symbols%4))))
                                        $fatal(1,"%m invalid COM/IDL");
                                end else if (tx_start[p][i]!=(symbols==0) ||
                                    (symbols==0 && tx_header[p][i*2+:2]!==HDR_OS) ||
                                    tx_data[p][i*W+:W]!=={BYTES{8'h66}} || |tx_k[p][i*BYTES+:BYTES])
                                    $fatal(1,"%m invalid EIOS block");
                            end
                            symbols+=BYTES;
                        end else begin
                            if (symbols) $fatal(1,"%m interrupted EIOSQ");
                            last_ts1=dut.sent==OS_TS1 && dut.block_offset==16-BYTES &&
                                dut.transmit.lane[0].saved[40];
                        end
                    end
                end else if (started && !hot_done[p] && (|tx_idle[p] || |tx_valid[p])) begin
                    if (state[p]!=DET_QUIET || !(&tx_idle[p]) || !(&tx_valid[p]) ||
                        gen[p]!=COMMON || symbols!=(COMMON==1 ? 4 : COMMON==2 ? 8 : 16))
                        $fatal(1,"%m invalid idle edge after %0d symbols",symbols);
                    hot_idle_at[p]=$time;
                    hot_done[p]=1;
                end
            end
        end
        int consecutive;
        bit boundary_lost;
        always @(posedge pclk) begin
            if (state[p]==L0) entered[p][gen[p]-1]<=1;
            if (state[p]!=(p==0 ? EQ2 : EQ3) || (dut.finished && dut.sent==OS_EIEOS))
                consecutive<=0;
            else if (dut.finished && dut.sent==OS_TS1) begin
                consecutive<=consecutive+1;
                if (gen[p]==COMMON && consecutive>=32) extended[p]<=1;
            end
            if (rst_n && rx_error[p] && l0[p]) begin
                // Block framing queues a marker before every SKP. Dropping
                // one marker forces recovery as soon as deskew sees it.
                if (!DROP_MARKER || !mask_skip || !dut.receive_path.deskew_error ||
                    dut.receive_path.deskew.pop!==1'b1 ||
                    dut.receive_path.lane_fault || dut.receive_path.deskew.marker!==({N{1'b1}}>>1))
                    $fatal(1,"%m unexpected L0 error, deskew %b markers %h",
                           dut.receive_path.deskew_error,dut.receive_path.deskew.marker);
                boundary_lost<=1;
            end
        end
        always @(state[p]) begin
            last_change=cycles;
            if (TRACE) $display("%0t p%0d state=%0d Gen%0d lanes=%0d",$time,p,state[p],gen[p],width[p]);
        end
    end

    task automatic exchange(input int speed);
        int sent[2], rcvd[2];
        logic [D-1:0] value;
        wait (&l0 && gen[0]==speed && gen[1]==speed);
        repeat (4) @(negedge clk);
        for (int p=0;p<2;p++) begin
            if (width[p]!==N || !link_up[p] || (N>1 && reversed[p]!=(p && REVERSE)))
                $fatal(1,"%m lane negotiation");
            sent[p]=0; rcvd[p]=0;
        end
        for (int t=0; t<5000 && (rcvd[0]<96 || rcvd[1]<96); t++) begin
            for (int p=0;p<2;p++) begin
                for (int j=0;j<B;j++) drive[p][8*j+:8]=sent[p]<96 ? 8'(1+sent[p]+j+97*p) : 0;
            end
            @(posedge clk);
            for (int p=0;p<2;p++) begin
                if (tx_take[p] && sent[p]<96) sent[p]++;
                if (data_valid[p] && (dout[p]!==0 || rcvd[p]!=0) && rcvd[p]<96) begin
                    for (int j=0;j<B;j++) value[8*j+:8]=8'(1+rcvd[p]+j+97*(1-p));
                    if (dout[p]!==value || kout[p]!==0)
                        $fatal(1,"%m Gen%0d port%0d beat%0d expected %h saw %h",speed,p,rcvd[p],value,dout[p]);
                    rcvd[p]++;
                end
            end
            @(negedge clk);
        end
        if (rcvd[0]!=96 || rcvd[1]!=96) $fatal(1,"%m missing data");
        drive[0]=0; drive[1]=0;
    endtask
    // Odd physical lanes arrive one cycle later in pipe_channel.
    wire [N-1:0] got_skip;
    for (genvar i=0;i<N;i++)
        assign got_skip[i]=port[0].dut.os_valid[i] &&
            (port[0].dut.os_kind[i*4+:4]==OS_SKP || port[0].dut.os_kind[i*4+:4]==OS_CTL ||
             port[0].dut.os_tail[i*4+:4]==OS_SKP);
    task automatic lose_signal;
        int window, quiet;
        bit [N-1:0] observed;
        window=8128<<port[0].pclk_rate;
        // An idle stream with real SKP sets must keep L0 alive.
        repeat(window+1) begin
            @(negedge clk);
            if (!(&l0)) $fatal(1,"healthy link left L0");
        end
        do @(negedge clk); while (!got_skip[N-1]);
        @(negedge clk);
        unplug_rx=1; quiet=0;
        while (l0[0]) begin
            observed|=got_skip;
            quiet++;
            @(negedge clk);
        end
        if (observed!==(SILENCE==2 ? ({N{1'b1}}>>1) : '0))
            $fatal(1,"SKP seen on unexpected set of lanes %h",observed);
        if (DROP_MARKER && (!port[0].boundary_lost || quiet>=window))
            $fatal(1,"missed SKP boundary mismatch");
        if ((!DROP_MARKER && quiet!=window) || state[0]!=RC_EXIT || !(&link_up) || !l0[1])
            $fatal(1,"silence %0d expected %0d states %0d/%0d",quiet,window,state[0],state[1]);
        wait(!l0[1]); @(negedge clk); unplug_rx=0;
        while (!(&l0)) begin
            if (!(&link_up)) $fatal(1,"lost link in silence recovery");
            @(negedge clk);
        end
        if (gen[0]!=COMMON || gen[1]!=COMMON) $fatal(1,"unexpected downshift");
        exchange(COMMON);
        $display("PASS L0 silence: %0d PCLK, lanes with SKP %h, data both ways",quiet,observed);
    endtask

    // RX_PM=1 collides with enter_sleep, RX_PM=2 with stream_paused.
    // Lane 0 reports disparity on four removed SKPs. Its three queued
    // idle bytes still have to retire before the receive error.
    task automatic sleep_at_skp;
        int fills=0, faults=0;
        bit [1:0] locked;
        if (W!=32 || N<2 || COMMON>2 || RX_PM>2) $fatal(1,"RX_PM needs legacy x2+ W32");
        wait(&l0 && gen[0]==COMMON && gen[1]==COMMON);
        repeat(2) do @(negedge clk); while (tx_valid[0]!=='1 || tx_k[0]!=='1 ||
                                           tx_data[0]!=={N{SKP,SKP,SKP,COM}});
        advance_skp=1; sleep_req=RX_PM==2;
        @(negedge clk); advance_skp=0; sleep_req=RX_PM==1;
        @(posedge clk);
        if (state[1] !== (RX_PM==1 ? L0 : PM_EXIT) || port[1].lane_error!==N'(1) ||
            {port[1].dut.pm_rx_pending,rx_error[1],port[1].stream_error}!==3'b100 ||
            (RX_PM==2 && !(pause_req[1] && tx_last[1] && tx_take[1])))
            $fatal(1,"missed PM collision at state %0d",state[1]);
        @(negedge clk); sleep_req=0;
        if (state[1] !== (RX_PM==1 ? RC_EXIT : RC_LOCK))
            $fatal(1,"pending cut entered state %0d",state[1]);
        do begin
            @(posedge clk);
            for (int p=0;p<2;p++) begin
                if (state[p]==RC_LOCK) locked[p]=1;
                if (!link_up[p] || gen[p]!=COMMON || power[p]!=0 || |tx_idle[p] ||
                    (tx_valid[p]==='1 && tx_k[p]==='1 && tx_data[p]==={N{IDL,IDL,IDL,COM}}))
                    $fatal(1,"p%0d unexpected sleep or rate change",p);
            end
            if (rx_error[1]) begin
                if (fills!=1 || port[1].stream_error!==1'b1) $fatal(1,"early cut");
                faults++;
            end
            if (data_valid[1] && |kout[1]) begin
                if (dout[1]!==0 || kout[1]!==B'(1)<<(3*N+(REVERSE ? N-1 : 0)) || faults)
                    $fatal(1,"partial idle %h K=%h",dout[1],kout[1]);
                fills++;
            end
            @(negedge clk);
        end while (!(&l0));
        if (!(&locked) || faults!=1) $fatal(1,"Recovery %b faults %0d",locked,faults);
        exchange(COMMON);
        $display("PASS Gen%0d x%0d RX_PM=%0d SKP disparity, partial idle, Recovery and 96 beats both ways",COMMON,N,RX_PM);
    endtask

    // Abort on the very first PM_WAIT clock, after the Endpoint has sent
    // the complete EIOSQ. Check actual 32-bit PIPE words and idle samples.
    task automatic abort_sleep;
        int words=0, idle_cycles=0, idle_ps;
        realtime last_word, arrival;
        if (W!=32 || (N!=1 && ABORT_PM!=2)) $fatal(1,"PM abort needs W32 and x1 for a Recovery");
        wait(&l0 && gen[1]==COMMON && gen[0]==COMMON);
        repeat(8) @(negedge clk);
        sleep_req=1; @(negedge clk); sleep_req=0;
        wait(state[1]==PM_EIOS);
        do begin
            @(posedge clk);
            if (&tx_valid[1] && !(|tx_idle[1])) begin
                if (COMMON<3 ? tx_k[1]!=='1 || tx_data[1]!=={N{IDL,IDL,IDL,COM}} :
                    tx_data[1]!=={B{EIOS}} || tx_start[1]!=={N{words==0}})
                    $fatal(1,"invalid EIOS word %0d",words);
                last_word=$realtime;
                words++;
            end
            @(negedge clk);
        end while (state[1]==PM_EIOS);
        if (state[1]!=PM_WAIT || words!=(COMMON==1 ? 1 : COMMON==2 ? 2 : 4))
            $fatal(1,"missing EIOSQ before PM_WAIT");
        pm_abort=1;
        if (ABORT_PM==2) begin
            // Check 8b/10b at 250 MHz. The partner EIOS reaches us
            // after the transient request clears but before Recovery.
            @(negedge clk); pm_abort=0;
            do @(posedge clk); while (state[1]==PM_WAIT && !port[1].got_eios);
            arrival=$realtime-last_word;
            if (state[1]!=PM_WAIT || !port[1].dut.training.received ||
                port[1].dut.training.idle_seen || port[1].dut.training.ticks>=3 || arrival>48ns)
                $fatal(1,"missing EIOS after a saved transient request");
            @(negedge clk);
            if (state[1]!=L1_ENTRY) $fatal(1,"lost EIOS after transient fault");
            wait(power[0]==2 && power[1]==2);
            $display("PASS Gen%0d x%0d transient request, partner EIOS at +%.1f ns, both in P1",COMMON,N,arrival);
        end else begin
            do begin
                @(posedge clk);
                if (power[1]!=0 || !link_up[1]) $fatal(1,"lost P0 during PM abort");
                if (tx_idle[1]) begin
                    if (!tx_valid[1]) $fatal(1,"idle without TxDataValid");
                    idle_cycles++;
                end
                @(negedge clk); pm_abort=0;
            end while (!(tx_valid[1] && !tx_idle[1]));
            idle_ps=idle_cycles*(16000>>port[1].pclk_rate);
            $display("Gen%0d PCLK %0d kHz EIOSQ words %0d idle %0d ps, restart %h",COMMON,
                62500<<port[1].pclk_rate,words,idle_ps,tx_data[1]);
            if (idle_ps<20000 || state[1]!=RC_LOCK) $fatal(1,"short PM abort idle");
            if (COMMON==1 ? tx_data[1][7:0]!=COM || !tx_k[1][0] :
                COMMON==2 ? tx_data[1]!={EIE,EIE,EIE,COM} :
                !tx_start[1] || tx_header[1]!=HDR_OS || tx_data[1]!=32'(exit_pattern(COMMON)))
                $fatal(1,"wrong recovery prefix");
            wait(&l0);
            if (gen[0]!=COMMON || gen[1]!=COMMON) $fatal(1,"changed speed");
            $display("PASS PM abort to Recovery and back to L0");
        end
    endtask

    task automatic wake_from_l2;
        wait(&l0 && gen[0]==COMMON && gen[1]==COMMON);
        repeat(8) @(negedge clk);
        sleep_req=1; @(negedge clk); sleep_req=0;
        wait(&stop_ok); @(negedge clk);
        for (int p=0;p<2;p++)
            if (state[p]!=L2_IDLE || power[p]!=3 || !(&tx_idle[p]) || !link_up[p])
                $fatal(1,"p%0d L2 entry",p);
        // Drive only the initiator. The other port wakes on PIPE RxElecIdle.
        leave_l2=1; @(negedge clk); leave_l2=0;
        if (BEACON==1) begin
            if (state[1]!=L2_WAKE) $fatal(1,"missing Beacon");
            while (state[1]==L2_WAKE) begin
                if (power[1]!=3 || |detect[1] || ~tx_idle[1]!=(N'(1)<<(REVERSE ? N-1 : 0)))
                    $fatal(1,"invalid EP Beacon");
                @(negedge port[1].pclk);
            end
        end
        wait(state[1]==DET_QUIET);
        exchange(COMMON);
        $display("PASS L2 wake %0d Gen%0d x%0d W%0d, 96 beats per direction",BEACON,COMMON,N,W);
    endtask
    task automatic disable_link;
        wait(&l0 && gen[0]==COMMON && gen[1]==COMMON);
        @(negedge clk); link_disable=1;
        wait(state[0]==DISABLED && state[1]==DISABLED);
        stuck_busy=DISABLE==3;
        if (DISABLE==5) begin
            // Release while the Gen1 return is still pending.
            wait(port[0].clock_request);
        end else if (DISABLE!=1) begin
            wait(&tx_idle[0] && &tx_idle[1]);
            repeat(DISABLE>=4 ? 80 : 16) @(negedge clk);
            if (DISABLE==6 && (state[1]!=DISABLED || power[1]!=2))
                $fatal(1,"false high-rate wake at EP, state %0d",state[1]);
            if (DISABLE==8) begin
                if (state[1]!=DISABLED) $fatal(1,"false wake on Lane without EIOS");
                wake=1; @(negedge clk); wake=0;
                wait(state[1]==DET_QUIET);
            end
            if (DISABLE==7 && state[1]!=DET_QUIET)
                $fatal(1,"missed restart at the first valid Gen1 sample");
        end
        @(negedge clk); link_disable=0;
        wait(state[0]==DET_QUIET);
        if (DISABLE==5) begin
            wait(port[0].dut.rate_ready);
            repeat(62000) begin
                @(negedge clk);
                if (state[0]!=DET_QUIET || power[0]!=0 || |detect[0])
                    $fatal(1,"short Detect after pending Gen1 return");
            end
        end
        if (DISABLE==3) begin
            // Only one idle command slot before the partner restarts.
            repeat(8) @(negedge clk);
            if (power[0]!=0) $fatal(1,"P1 without idle");
            stuck_busy=0;
            @(negedge clk);
            if (power[0]!=2 || port[0].dut.rate_ready) $fatal(1,"missed P1 slot");
        end else begin
            wait(power[0]==2);
            repeat(8) @(negedge clk);
        end
        stuck_busy=1;
        wait(state[0]==DET_ACTIVE);
        @(negedge clk); stuck_busy=0;
        exchange(COMMON);
        $display("PASS Disable Gen%0d x%0d W%0d early=%b P1 and bidirectional traffic",COMMON,N,W,DISABLE==1);
    endtask
    initial begin
        if (!BEACON && HOT>=3 && (W!=32 || FLOOR!=62500 || (HOT==5 ? COMMON<=1 : COMMON!=1)))
            $fatal(1,"Hot Reset needs 32-bit PIPE, 62.5 MHz floor and HOT=5 for Gen2+");
        if (GEN2_LEVEL && (W!=32 || MAX_GEN!=3 || PEER_GEN!=2 ||
            (FLOOR!=250000 && PCLK_GEN2_KHZ!=250000)))
            $fatal(1,"GEN2_LEVEL needs W=32 MAX_GEN=3 PEER_GEN=2 and Gen2 PCLK 250 MHz");
        target=COMMON; drive[0]=0; drive[1]=0;
        repeat (4) @(negedge clk);
        rst_n=1; wake=1;
        repeat (5) @(negedge clk);
        wake=0;
        if (BEACON!=0) begin wake_from_l2(); $finish; end
        if (HOT!=0) begin
            wait(&l0 && gen[0]==COMMON && gen[1]==COMMON);
            @(negedge clk); hot_reset=1;
            if (HOT!=2) begin
                wait(port[0].dut.training.hot_confirmed);
                do @(negedge clk); while (port[0].dut.sent!=OS_TS1 || port[0].dut.block_offset!=W/8);
                hot_reset=0;
            end
            if (HOT>=3) begin
                wait(hot_done[0]);
                if (!(&port[0].rx_valid)) $fatal(1,"missing EP traffic");
                if (HOT==5) begin
                    wait(gen[0]==1 && port[0].dut.rate_ready);
                    @(negedge clk);
                    if (state[1]!=HOT_RESET || gen[1]!=COMMON ||
                        port[0].dut.timer_pclk>=port[1].dut.timer_pclk)
                        $fatal(1,"no split-rate Hot Reset interval");
                    $display("RP Gen1 %0d kHz, EP Gen%0d %0d kHz",62500<<port[0].dut.timer_pclk,
                             gen[1],62500<<port[1].dut.timer_pclk);
                    while (!hot_done[1]) begin
                        if (|port[0].rx_idle || |port[0].rx_valid || power[0]!=0 ||
                            state[0]!=DET_QUIET || |detect[0] || !(&tx_idle[0]))
                            $fatal(1,"RP lost high-rate carrier or started detection early");
                        @(negedge clk);
                    end
                end
                // HOT=4 holds the RP's EI detector busy beyond the 12 ms
                // timeout. Only the LTSSM may advance before real idle.
                stuck_busy=HOT==4;
                while (!(&port[0].rx_idle)) begin
                    if (state[0]!=($time-hot_idle_at[0]<12192us ? DET_QUIET : DET_ACTIVE) ||
                        power[0]!=0 || !(&tx_idle[0]) || |detect[0])
                        $fatal(1,"RP state %0d power %0d during EP traffic at +%0d ns",state[0],power[0],$time-hot_idle_at[0]);
                    if ($time-hot_idle_at[0]>=12192us+128ns) stuck_busy=0;
                    @(negedge clk);
                end
                $display("RP waited %0d ns for EP electrical idle",$time-hot_idle_at[0]);
                wait(power[0]==2 && power[1]==2 && port[0].dut.rate_ready && port[1].dut.rate_ready);
                @(negedge clk);
                if (state[0]!=(HOT==4 ? DET_ACTIVE : DET_QUIET) || state[1]!=DET_QUIET)
                    $fatal(1,"unexpected Detect state after idle");
                // RP reaches the 12 ms timeout before the EP. Its Polling
                // TS1s should wake the EP without an injected idle exit.
                wait(&detect[0]);
                if ($time-hot_idle_at[0]<12ms || $time-hot_idle_at[0]>18ms)
                    $fatal(1,"RP Detect.Quiet duration %0d ns",$time-hot_idle_at[0]);
                wait(&detect[1]);
                if ($time-hot_idle_at[1]>=12192us || state[0]!=POLL_ACTIVE || |tx_idle[0] || &port[1].rx_idle)
                    $fatal(1,"EP did not wake on RP traffic");
                if (HOT==5) exchange(COMMON);
                else wait(&l0);
            end
            // Check the RP release or missing reply at the negotiated rate.
            // Gen1 also follows the EP for 2 ms after the last reset pair.
            wait(hot_done[0] && (HOT==2 || COMMON>1 || hot_done[1]));
            $display("PASS Hot Reset Gen%0d x%0d W%0d RP timeout=%b EP checked=%b",COMMON,N,W,HOT==2,hot_done[1]);
            $finish;
        end
        if (DISABLE!=0) begin disable_link(); $finish; end
        if (RX_PM!=0) begin sleep_at_skp(); $finish; end
        if (ABORT_PM!=0) begin abort_sleep(); $finish; end
        exchange(COMMON);
        if (GEN2_LEVEL) begin
            target=3; retrain=1; @(negedge clk); retrain=0;
            wait(&fir_pass);
            exchange(2);
            $display("PASS Gen2 same-rate speed negotiation x%0d, -3.5 to -6 dB, both directions",N);
            $finish;
        end
        if (SILENCE) lose_signal();
        if (!entered[0][0] || !entered[1][0]) $fatal(1,"initial link rate");
        if (COMMON>=3 && !(&extended)) $fatal(1,"short EQ training %b",extended);
        if (COMMON==5 && (eq_done[0]!==(BYPASS ? 4 : 7) || eq_done[1]!==eq_done[0] || !(&precoded)))
            $fatal(1,"incomplete EQ or precoding");
        if (BYPASS && COMMON==5 && |(entered[0][3:1] | entered[1][3:1]))
            $fatal(1,"intermediate speed used during bypass");
        target=1; retrain=1;
        @(negedge clk);
        retrain=0;
        if (COMMON>1) exchange(1);
        if (FIR_ACK!=0) begin
            target=COMMON; retrain=1; @(negedge clk); retrain=0;
            exchange(COMMON);
            if (!(&fir_pass)) $fatal(1,"missing delayed FIR return");
        end
        $display("PASS PHY link: x%0d W%0d Gen%0d, reverse=%b, EQ=%b, bidirectional data and downshift",
                 N,W,COMMON,REVERSE,eq_done[0]);
        $finish;
    end
    if (RX_DELAY>0) initial begin
        if (BEACON<1 || BEACON>2 || COMMON!=1) $fatal(1,"RX_DELAY needs Gen1 L2");
        wait(sleep_req);
        repeat(2000) begin
            @(negedge clk);
            if (&stop_ok) break;
        end
        if (!(&stop_ok)) $fatal(1,"buffered EIOS: L2 stalled at %0d/%0d",state[0],state[1]);
        $display("Buffered Gen1 EIOS on both ports, %0d PCLK delay",RX_DELAY);
    end
    if (LOCAL_CLOCK) initial #20ms $fatal(1,"PHY timeout: states %0d/%0d",state[0],state[1]);
    else always @(posedge clk) begin
        cycles++;
        if (DISABLE!=0 ? cycles>300000 : HOT!=0 ? cycles>(HOT>=3 ? 900000 : 300000+(140000<<port[0].pclk_rate)) :
            cycles>(SILENCE ? 1500000 : 240000) ||
            cycles-last_change>(SILENCE ? 1100000 : 20000*(32/W)*(FLOOR>62500 ? FLOOR/62500 : 1)))
            $fatal(1,"timeout: states %0d/%0d, rates %0d/%0d, TS counts %0d/%0d, runs %h/%h",
              state[0],state[1],gen[0],gen[1],port[0].dut.training.count,port[1].dut.training.count,
              port[0].dut.run,port[1].dut.run);
    end
endmodule
