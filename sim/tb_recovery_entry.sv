// RcvrLock can finish on TS2. RcvrCfg must then distinguish a new TS2
// from an EIOS or silence immediately following the last lock sequence.
module tb_recovery_entry #(parameter bit ROOT=1, EQ_REQUEST=0, parameter int RESTORE=0,
                           HISTORY=3, RX_BEAT=3, RETURN_GEN=HISTORY==5 ? 4 : HISTORY, ARM_EQ=0,
                           parameter bit SOFTWARE=0, WAKE_EQ=0);
    import pcie_pkg::*;
    localparam bit FRESH=RESTORE!=0 && HISTORY<3 && RETURN_GEN==3;
    localparam bit REUSE=RESTORE!=0 && HISTORY==4;
    localparam bit CACHE=RESTORE!=0 && HISTORY==5;
    localparam bit SAME=CACHE && RETURN_GEN==5;
    localparam int G=ARM_EQ ? ARM_EQ : RESTORE!=0 ? (CACHE ? 3 : RETURN_GEN) : EQ_REQUEST ? 3 : 2;
    localparam int LIMIT=RESTORE!=0 ? RESTORE : G;
    bit clk, rst_n, upgrade, recover, retrain, loopback, write_eq, peer_ts1;
    bit [2:0] target_speed=SAME && SOFTWARE ? 2 : LIMIT;
    bit [2:0] request_at, offer=CACHE || REUSE ? HISTORY : RESTORE!=0 ? 1 : G;
    wire [2:0] proposed_gen, eq_done;
    wire [1:0] bw_event;
    wire [7:0] rates;
    wire preset_exchange;
    bit [2:0] gen=1;
    bit [1:0] beat, fault;
    int ts2_count;
    bit eq_at_start;
    wire [5:0] state;
    wire [2:0] target_gen, eq_event;
    wire [3:0] request, run;
    wire detect, link_up, in_l0, stop_stream, tx_enable, clear_runs;
    wire [79:0] last_ts;
    wire ts2, link_pad, lane_pad, disable_pair;
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire width_pad=state==CFG_WIDTH_START || (ROOT && state==CFG_WIDTH_ACCEPT);
    wire direct=CACHE && offer==5;
    wire command=retrain || (REUSE && SOFTWARE && offer==4);
    wire change=ARM_EQ ? rates[7] : RESTORE!=0 ? rates[7] || (!command && gen==request_at) : upgrade && gen==1;
    wire resize=loopback && state==RC_CONFIG;
    wire peer_ts2=(request==OS_TS2 && !resize) || (!ARM_EQ && state==RC_LOCK && (RESTORE!=0 ? !change : gen==G)) ||
                  (!ROOT && (state==CFG_LANE_WAIT || state==CFG_LANE_ACCEPT));
    wire [2:0] cap=RESTORE!=0 && state<CFG_COMPLETE ? HISTORY[2:0] : offer;
    wire [7:0] rate={change,1'b0,rate_mask(cap),1'b0};
    wire [31:0] fields=gen<3 ? {4{peer_ts2 ? TS2_ID : TS1_ID}} :
                       peer_ts2 ? (ARM_EQ ? 32'h45454500 : 32'h45454580) : state==EQ1 ? 32'h000c2821 :
                       peer_ts1 || state==RC_LOCK || resize || state==CFG_WIDTH_START || state==LB_ENTRY ? 32'h00280020 : 32'h80280023;
    // A corrupt symbol in every fourth set delays the first run of
    // eight. Earlier requests still advance the ordinary TS2 count.
    wire broken=FRESH && HISTORY==2 && state==RC_CONFIG && gen==1 &&
                ts2_count<32 && ts2_count%4==3;
    wire [7:0] ctrl=loopback && state==CFG_WIDTH_START ? 8'h44 : state==LB_ENTRY ? 8'h04 :
                    direct && state<=CFG_COMPLETE ? 8'h40 : 8'd0;
    wire [79:0] ts={fields,ctrl,rate,8'd32,16'd0,COM};
    wire finished=tx_enable && (beat==3 || (gen<3 && request==OS_DATA));
    wire cut=state==RC_CONFIG && gen==2 && fault!=0;
    bit peer_l1, peer_eios, electrical_idle;
    wire eios=state==RC_WAIT || (cut && fault==1) || peer_eios;
    wire [3:0] os_kind=eios ? OS_EIOS : broken ? OS_BAD : peer_ts2 ? OS_TS2 : OS_TS1;
    wire arrival=FRESH && state==RC_CONFIG && gen==1 ? beat==RX_BEAT : finished;
    wire force_eq;
    wire os_valid=eios || peer_ts1 || (!cut && arrival && (request==OS_TS1 || request==OS_TS2));
    if (ARM_EQ) begin
        pcie_config #(.ROOT_PORT(1),.LANES(1),.MAX_GEN(G)) cfg(
            .clk,.rst_n,.hot_reset(1'b0),.write(write_eq),.addr(12'h124),.be(4'h1),
            .wdata(32'd1),.state,.gen,.force_eq);
    end else assign force_eq=0;
    wire got_eios, sleep, ack_only;
    if (WAKE_EQ) begin
        pcie_pm #(.ROOT_PORT(1)) pm(
            .clk,.rst_n,.in_l0,.dl_active(link_up),.outstanding(1'b0),.rx_pm_l1(peer_l1),
            .rx_pm_l23(1'b0),.rx_pm_aspm(1'b0),.got_eios,.ack_only,.enter_sleep(sleep));
    end else assign sleep=0;
    always #5 clk=!clk;
    always @(posedge clk) begin
        gen<=target_gen;
        if (state!=RC_CONFIG) ts2_count<=0;
        else if (os_valid && request==OS_TS2) ts2_count<=ts2_count+1;
        // As in the PHY, the start of a set fixes its complete contents.
        if (beat==0) eq_at_start<=preset_exchange;
        beat<=!tx_enable || finished ? 0 : beat+1'b1;
        if (gen==G) upgrade<=0;
    end
    pcie_ts_watch watch(
        .clk,.rst_n,.clear(clear_runs),.legacy(gen<3),.check_retimers(1'b0),.state,
        .os_valid,.inverted(1'b0),.pad_link(polling || resize),.pad_lane(polling || resize || width_pad),
        .os_kind,.ts,.keep(4'b0),.run,.ts2,.link_pad,.lane_pad,.disable_pair,.last(last_ts));
    pcie_ltssm #(.LANES(1),.MAX_GEN(LIMIT),.ROOT_PORT(ROOT)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed,.retrain(command ? recover : ROOT && upgrade),
        .link_disable(1'b0),.hot_reset(1'b0),.dl_active(link_up),.recovery_req((recover && !command) || (!ROOT && upgrade)),
        .received_dllp(1'b0),.disable_bypass(!direct),.auto_speed_disable(1'b1),
        .extended_sync(1'b0),.force_eq,.select_deemphasis(1'b0),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'b0),.tx_margin(3'b0),.loop_end(1'b0),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep(sleep),.got_eios,.enter_l2(1'b0),.wake_link(1'b0),.clock_request(1'b0),.target_pclk(5'(gen-1)),
        .pclk_rate(5'(gen-1)),.gen,
        .at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready(1'b1),.detect_done(detect),.detected(1'b1),.rx_elec_idle(electrical_idle),
        .rx_valid(1'b1),.os_valid,.inverted(1'b0),.ts2,.link_pad,.lane_pad,.disable_pair,
        .os_kind,.os_tail(4'b0),.run,.idles(4'd8),.last_ts,.set_start(|tx_enable && beat==0),
        .finished,.stream_paused(stop_stream),
        .packet_start(1'b0),.sent(request),.eq_accepted(1'b1),.setting_error(1'b0),
        .state,.target_gen,.detect,.tx_enable,.link_up,.in_l0,.clear_runs,.request,.stop_stream,.eq_event,
        .rates,.proposed_gen,.preset_exchange,.eq_done,.bw_event);
    initial begin
        if (ARM_EQ) begin
            repeat(3) @(negedge clk); rst_n=1;
            wait(in_l0 && gen==G); @(negedge clk);
            for (int n=0;n<3;n++) begin
                bit phase1;
                phase1=0;
                if (WAKE_EQ) begin
                    peer_l1=1; @(negedge clk); peer_l1=0;
                    wait(ack_only); repeat(4) @(negedge clk);
                    peer_eios=1; @(negedge clk); peer_eios=0; electrical_idle=1;
                    wait(state==L1_IDLE); repeat(64) @(negedge clk);
                end
                if (n==0) begin
                    write_eq=1; @(negedge clk); write_eq=0;
                    if (force_eq!==1 || state!==(WAKE_EQ ? L1_IDLE : L0)) $fatal(1,"Perform Equalization");
                end
                write_eq=n==1;
                if (WAKE_EQ) begin
                    electrical_idle=0; @(negedge clk);
                    if (state!=RC_LOCK) $fatal(1,"remote L1 exit missed");
                end else begin
                    peer_ts1=1; @(negedge clk); peer_ts1=0;
                    if (state!=RC_EXIT) $fatal(1,"peer TS1 missed");
                end
                write_eq=0;
                while (!in_l0) begin
                    if (!link_up || gen!=G || |bw_event) $fatal(1,"unexpected link change");
                    if (state==EQ1) begin
                        if (force_eq || dut.eq_status[4*(G-3)+:4]!==0) $fatal(1,"EQ1 entry status");
                        phase1=1;
                    end
                    @(negedge clk);
                end
                if (phase1!=(n<2) || force_eq!==0 || dut.eq_status[4*(G-3)+:4]!==4'hf)
                    $fatal(1,"Recovery %0d EQ=%0d command=%b",n,phase1,force_eq);
            end
            $display("PASS Gen%0d Perform Equalization on peer Recovery, L1 exit=%b",G,WAKE_EQ);
            $finish;
        end
        if (SAME) begin
            // Keep the negotiated bypass through ordinary Recovery, a
            // same-rate handshake and software changes to Gen2 and back.
            repeat(3) @(negedge clk); rst_n=1;
            if (SOFTWARE) begin
                // Only the peer offered bypass at boot. Raising Target Link
                // Speed later must still train all intermediate rates.
                wait(in_l0 && gen==2); repeat(4) @(negedge clk);
                target_speed=5; retrain=1; recover=1;
                for (int g=3;g<=5;g++) begin
                    @(negedge clk); recover=0;
                    wait(in_l0); @(negedge clk);
                    if (gen!=g || eq_done!=(1<<(g-2))-1)
                        $fatal(1,"expected Gen%0d, got Gen%0d EQ=%b",g,gen,eq_done);
                end
                // Re-enter Configuration with three trained rates and
                // request Enhanced Loopback without a trip to Detect.
                loopback=1; retrain=0; recover=1; @(negedge clk); recover=0;
                wait(state==CFG_WIDTH_START); @(negedge clk);
                if (dut.eq_status!==12'hfff) $fatal(1,"prior training %h",dut.eq_status);
                wait(state==EQ1);
                do begin
                    @(negedge clk);
                    if (dut.eq_status!==12'h0ff) $fatal(1,"loop EQ status %h state=%d",dut.eq_status,state);
                end while (state!=LB_ACTIVE);
                $display("PASS Gen2 to Gen5 stepwise EQ, Enhanced Loopback cleared only Gen5 status");
                $finish;
            end
            wait(in_l0 && gen==5); @(negedge clk);
            if (eq_done!==3'b100) $fatal(1,"initial bypass EQ=%b",eq_done);
            for (int n=0;n<4;n++) begin
                int events;
                bit speed;
                events=0; speed=0;
                target_speed=n==2 ? 2 : 5; retrain=n>=2;
                request_at=n==1 ? 5 : 0;
                recover=1; @(negedge clk); recover=0;
                while (!in_l0) begin
                    if (state==RC_SPEED) begin request_at=0; speed=1; end
                    if ((state==RC_LOCK || state==RC_CONFIG) && rates[5:1]!==rate_mask(target_speed))
                        $fatal(1,"Gen%0d Recovery %0d advertised %h",gen,n,rates);
                    if (!link_up || preset_exchange || (state>=EQ0 && state<=EQ3))
                        $fatal(1,"lost Gen5 cache");
                    if (|bw_event) events++;
                    @(negedge clk);
                end
                if (gen!==target_speed || eq_done!=4 || speed!=(n!=0) || events!=(n>=2))
                    $fatal(1,"Recovery %0d Gen%0d speed=%b events=%0d",n,gen,speed,events);
            end
            $display("PASS Gen5 Recovery with/without speed change and Gen5 -> Gen2 -> Gen5, EQ=%b",eq_done);
            $finish;
        end
        if (RESTORE!=0) begin
            int sets, events;
            repeat(3) @(negedge clk); rst_n=1;
            wait(in_l0 && gen==(CACHE || REUSE ? HISTORY : 1)); @(negedge clk);
            if (REUSE && eq_done!=3) $fatal(1,"expected Gen3 and Gen4 cached");
            if (CACHE && eq_done!=4) $fatal(1,"expected only Gen5 cached");
            // Withdraw a higher offer, then restore it on a peer-initiated
            // upgrade. After bypass the withdrawal first returns us to Gen1.
            for (int n=FRESH ? 2 : CACHE || REUSE ? 1 : 0;n<(CACHE ? 4 : 3);n++) begin
                offer=n==0 ? HISTORY : n==1 ? 1 : RETURN_GEN;
                request_at=CACHE || REUSE || n==2 ? gen : 0;
                sets=0;
                recover=1; @(negedge clk); recover=0;
                // A local Retrain takes two cached steps. A peer request
                // has only one Recovery while autonomous changes are off.
                while (!in_l0 || (command && gen==3)) begin
                    if (!link_up) $fatal(1,"Link dropped on offer %0d",n);
                    if (state==RC_CONFIG && finished && n>=2 && (gen==request_at || (command && gen==3 && rates[7]))) begin
                        logic [2:0] expected;
                        expected=REUSE && !(command && gen==1) ? 4 : n+1;
                        if (!rates[7] || rates[5:1]!==rate_mask(expected))
                            $fatal(1,"wrong TS2 rates=%h",rates);
                        if (FRESH && !eq_at_start) begin
                            if (sets) $fatal(1,"returned to standard TS2");
                        end else begin
                            if (FRESH && ts2_count<(HISTORY==2 ? 40 : 8))
                                $fatal(1,"premature EQ TS2 after %0d sets",ts2_count);
                            if (eq_at_start!==(!REUSE && (FRESH || HISTORY>=3)) ||
                                proposed_gen!==(FRESH || HISTORY>=3 ? expected : 2))
                                $fatal(1,"TS2 %0d preset=%b proposed=%d",ts2_count,eq_at_start,proposed_gen);
                            sets++;
                        end
                    end
                    if (state>=EQ0 && state<=EQ3 && (REUSE || rates[5:1]!==rate_mask(gen)))
                        $fatal(1,"EQ advertised %h",rates);
                    if (|bw_event) begin
                        if ((!CACHE && !REUSE && n!=2) || bw_event!=1) $fatal(1,"unexpected bandwidth event %b",bw_event);
                        events++;
                    end
                    @(negedge clk);
                end
                if (gen!=(n<2 ? 1 : n==2 ? G : 4)) $fatal(1,"offer %0d Gen%0d",n,gen);
                if (n>=2 && sets<(command ? 160 : n==2 ? 32 : 128)) $fatal(1,"short TS2 run %0d",sets);
                repeat(16) begin
                    @(negedge clk);
                    if (!in_l0) $fatal(1,"unexpected autonomous recovery");
                end
            end
            if (events!=(CACHE || command ? 3 : REUSE ? 2 : 1) || eq_done!==(CACHE ? 7 : REUSE ? 3 : G==3 ? 1 : 0))
                $fatal(1,"BW=%0d EQ=%b",events,eq_done);
            $display("PASS RP%0d SW=%b history=%0d offer=%0d RX beat=%0d Gen%0d TS2=%0d BW=%0d EQ=%b",
                     LIMIT,SOFTWARE,HISTORY,RETURN_GEN,RX_BEAT,gen,sets,events,eq_done);
            $finish;
        end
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
