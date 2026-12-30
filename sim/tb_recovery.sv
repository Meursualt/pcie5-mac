// A training partner that can withdraw a speed, withhold idle, or
// acknowledge a directed Hot Reset. Uses the real LTSSM timeout counters.
module tb_recovery #(parameter bit TIMING=0, TAIL=0, POWER=0, HISTORY=0, IDLE_EXIT=0, parameter int RETRY=0,
    parameter int L1_GEN=0, parameter bit L1_TIMER=0, CTL_TAIL=0);
    import pcie_pkg::*;
    bit clk, rst_n, retrain, dl_active, hot_reset, idle_ok=1, pause_grant, acknowledge;
    bit disable_bypass=1, force_eq;
    bit [2:0] target_speed=1, gen=1;
    bit [4:0] offered=7;
    bit peer_change, peer_auto, abort_cfg, recovery_req;
    bit mute_cfg, inject_exit, inject_ts, first_pair;
    bit enter_sleep, enter_l2, wake_link, peer_idle, control_tail;
    wire [3:0] target_power;
    wire pclk_stop_ok;
    wire [1:0] bw_event;
    int managed, autonomous;
    wire [5:0] state;
    wire [3:0] request;
    wire [2:0] target_gen;
    wire [7:0] rates, control;
    wire link_up, in_l0, detect, stop_stream, tx_enable;
    wire [4:0] pclk_rate=5'(gen-1);
    wire ts2=state==POLL_CONFIG || state==CFG_COMPLETE || state==RC_CONFIG;
    wire both=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire lane_pad=both || state==CFG_WIDTH_START || state==CFG_WIDTH_ACCEPT;
    wire drop=abort_cfg && state==RC_CONFIG;
    wire train=tx_enable && state!=L0 && state!=RC_IDLE && state!=CFG_IDLE &&
               state!=PM_EXIT && state!=PM_EIOS &&
               !drop && !(mute_cfg && state==RC_CONFIG);
    bit [8:0] idle_phase;
    always @(posedge clk) idle_phase<=!in_l0 || idle_phase==319 ? 0 : idle_phase+1'b1;
    wire skip=RETRY!=0 && in_l0 && idle_phase==319;
    wire [7:0] peer_control=state==HOT_RESET && acknowledge ? 8'h01 : !disable_bypass ? 8'h40 : 0;
    wire [7:0] peer_rates={rates[7] || peer_change,peer_auto,offered,1'b0};
    wire [1:0] ec=state==EQ1 ? 1 : state==EQ2 || state==EQ3 ? 3 : 0;
    wire [79:0] ts={30'b0,ec,peer_control,peer_rates,32'h0};
    bit [1:0] beat;
    wire finished=tx_enable && (beat==3 || (request==OS_DATA && gen<3));
    bit tail_done;
    wire pending=TAIL && state==RC_EIOS && gen==2 && !tail_done;
    wire [3:0] sent=pending ? OS_TS2 : request;
    always #5 clk=!clk;
    always @(posedge clk) begin
        gen<=target_gen;
        if (pending && finished) tail_done<=1;
        beat<=!tx_enable || finished ? 0 : beat+1'b1;
        if (!rst_n) begin managed=0; autonomous=0; end
        else begin
            if (bw_event[0]) managed++;
            if (bw_event[1]) autonomous++;
        end
    end
    pcie_ltssm #(.LANES(1),.ROOT_PORT(1),.L1_100MS_TIMEOUT(L1_TIMER)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed,.retrain,.link_disable(1'b0),.hot_reset,
        .dl_active,.recovery_req,.bw_event,.disable_bypass,.auto_speed_disable(RETRY!=0),
        .extended_sync(1'b0),.force_eq,.select_deemphasis(1'b0),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'd0),.tx_margin(3'd0),.loop_end(1'b0),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep,.enter_l2,.wake_link,.target_power,.pclk_stop_ok,
        .clock_request(1'b0),.target_pclk(pclk_rate),
        .pclk_rate,.gen,.at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready(1'b1),.detect_done(detect),.detected(1'b1),
        .rx_elec_idle((state==pcie_pkg::RC_WAIT && gen==1) || state==pcie_pkg::L1_IDLE ||
                      state==pcie_pkg::L2_IDLE),.rx_valid(1'b1),
        .os_valid(train || drop || skip || inject_exit || inject_ts || peer_idle || control_tail),.disable_pair(1'b0),.inverted(1'b0),.ts2,
        .link_pad(both),.lane_pad,
        .os_tail(control_tail ? pcie_pkg::OS_CTL :
            first_pair || (peer_idle && enter_l2) ? pcie_pkg::OS_EIOS : pcie_pkg::OS_DATA),
        .os_kind(control_tail ? pcie_pkg::OS_BAD : skip ? pcie_pkg::OS_SKP : inject_exit ? pcie_pkg::OS_EIEOS :
            peer_idle && enter_l2 ? pcie_pkg::OS_SKP : drop || peer_idle ? pcie_pkg::OS_EIOS :
            ts2 ? pcie_pkg::OS_TS2 : pcie_pkg::OS_TS1),
        .run(train && !first_pair ? 4'd8 : 4'd0),.idles(idle_ok ? 4'd8 : 4'd0),.last_ts(ts),
        .set_start(|tx_enable && beat==0),
        .finished,.stream_paused(pause_grant && stop_stream),.packet_start(1'b0),.sent,.eq_accepted(1'b1),
        .received_dllp(1'b0),.setting_error(1'b0),.state,.target_gen,.detect,.tx_enable,
        .link_up,.in_l0,.request,.rates,.control,.stop_stream);
    task automatic restart;
        rst_n=0; idle_ok=1; offered=7; dl_active=0;
        target_speed=1; pause_grant=0;
        repeat(3) @(negedge clk); rst_n=1;
        wait(in_l0); @(negedge clk);
    endtask
    task automatic train_again;
        retrain=1; @(negedge clk); retrain=0;
        pause_grant=1; @(negedge clk); pause_grant=0;
    endtask
    // Gen3 with 32-bit PIPE. Restart an inference window three clocks
    // into a four-clock timer tick. Check both sides of its exact boundary.
    task automatic quiet_window(input bit failed);
        int clocks;
        clocks=failed ? 500 : 147;
        restart();
        target_speed=3; dl_active=1; pause_grant=1;
        wait(gen==3 && in_l0); @(negedge clk);
        if (failed) begin
            mute_cfg=1; recovery_req=1; @(negedge clk); recovery_req=0;
            wait(state==RC_CONFIG); @(negedge clk);
            repeat(1015999) @(negedge clk);
            if (state!=RC_CONFIG) $fatal(1,"short 4 ms RcvrCfg timeout");
            @(negedge clk); mute_cfg=0;
            if (state!=RC_EIOS) $fatal(1,"RcvrCfg inference");
        end else target_speed=1;
        wait(state==RC_WAIT && gen==3); @(negedge clk);
        repeat(2) @(negedge clk);
        inject_ts=!failed; inject_exit=failed;
        @(negedge clk); inject_exit=0; inject_ts=0;
        repeat(clocks-1) @(negedge clk);
        if (state!=RC_WAIT) $fatal(1,"short quiet interval %0d",clocks);
        @(negedge clk);
        if (state!=RC_SPEED) $fatal(1,"late speed transition %0d",clocks);
        wait(in_l0); @(negedge clk);
        if (gen!=1 || !link_up) $fatal(1,"lost link");
    endtask
    task automatic sleep_exchange(input bit l2, early, lost);
        restart(); pause_grant=1; dl_active=1;
        if (L1_GEN!=0) begin
            target_speed=3'(L1_GEN); offered=31; disable_bypass=0;
            wait(in_l0 && gen==3'(L1_GEN)); @(negedge clk);
        end
        enter_l2=l2; enter_sleep=1; peer_idle=early;
        @(negedge clk); enter_sleep=0; peer_idle=0;
        if (!early) begin
            wait(state==PM_WAIT); @(negedge clk);
            if (CTL_TAIL) begin
                // At the last PCLK an incomplete block and a complete
                // four-symbol Control SKP share one receiver event.
                repeat((8128<<(L1_GEN-1))-1) @(negedge clk);
                if (state!=PM_WAIT) $fatal(1,"short PM wait");
                control_tail=1; @(negedge clk); control_tail=0;
            end
            repeat(lost ? 8128<<(gen-1) : 57) begin
                if (state!=PM_WAIT || tx_enable || target_power!=0 || !link_up)
                    $fatal(1,"did not wait in P0 for peer EIOS");
                @(negedge clk);
            end
            if (!lost) begin peer_idle=1; @(negedge clk); peer_idle=0; end
        end
        if (lost) begin
            if (state!=RC_LOCK || !link_up) $fatal(1,"missing EIOS recovery");
            wait(in_l0);
        end else begin
            wait(state==(l2 ? L2_IDLE : L1_IDLE));
            if (L1_GEN!=0) begin
                int clocks;
                bit timed;
                timed=L1_TIMER && L1_GEN>=3;
                // Count whole nominal clock periods from the L1.Idle edge.
                clocks=(timed ? 6350000 : 9375000)<<(L1_GEN-1);
                @(negedge clk);
                repeat(clocks) begin
                    @(negedge clk);
                    if (state!=L1_IDLE || target_power!=2 || tx_enable || !link_up)
                        $fatal(1,"early L1 exit Gen%0d",L1_GEN);
                end
                if (!timed) wake_link=1;
                @(negedge clk); wake_link=0;
                if (state!=RC_LOCK || !link_up) $fatal(1,"missed L1 recovery");
                wait(in_l0);
                if (!link_up || gen!=3'(L1_GEN)) $fatal(1,"changed rate after L1");
                $display("PASS Gen%0d L1: timer=%b clocks=%0d timed exit=%b",L1_GEN,L1_TIMER,clocks,timed);
            end else begin
                repeat(12) @(negedge clk);
                if (!link_up || target_power!=(l2 ? 3 : 2) || tx_enable || pclk_stop_ok!==l2)
                    $fatal(1,"link power state");
                wake_link=1; @(negedge clk); wake_link=0;
                if (l2 ? (state!=DET_QUIET || link_up) : (state!=RC_LOCK || !link_up))
                    $fatal(1,"wrong power exit");
            end
        end
    endtask
    // Independent wall clock for a wait spanning two PIPE rates.
    bit count_window;
    longint elapsed_ns;
    always @(posedge clk) if (count_window)
        elapsed_ns<=elapsed_ns+(gen==1 ? 16 : 8);
    task automatic speed_retry;
        int clocks, prior_changes;
        if (RETRY==5) begin
            target_speed=5; offered=31; disable_bypass=0; pause_grant=1;
            repeat(3) @(negedge clk); rst_n=1;
            wait(in_l0 && gen==5); @(negedge clk);
            if (dut.eq_done!=4) $fatal(1,"expected direct Gen5");
            disable_bypass=1;
        end else restart();
        dl_active=1;
        if (RETRY==6 || RETRY>=8) begin
            target_speed=3; train_again(); wait(in_l0 && gen==3); @(negedge clk);
        end
        if (gen!=1) begin
            target_speed=1; train_again(); wait(in_l0 && gen==1); @(negedge clk);
        end
        target_speed=RETRY>=9 ? 3 : 2;
        train_again();
        if (!rates[7] || rates[5:1]!=rate_mask(target_speed)) $fatal(1,"missing speed attempt");
        if (RETRY>=10) begin
            // Requested Gen3, negotiated Gen2. Compare a successful
            // change with loss of TS2 on the new link.
            wait(state==RC_CONFIG); offered=3;
            if (RETRY==11) begin
                wait(in_l0); @(negedge clk);
                if (gen!=2 || !link_up) $fatal(1,"negotiated Gen2 failed");
                train_again();
                if (!rates[7] || rates[5:1]!=3) $fatal(1,"expected Gen2 cap");
                offered=7; wait(in_l0); @(negedge clk);
                if (gen!=2) $fatal(1,"unsafe change of current speed offer");
                train_again(); wait(in_l0); @(negedge clk);
                if (gen!=3 || !link_up) $fatal(1,"did not unlock Gen3");
                $display("PASS requested Gen3, retained negotiated Gen2 until new Gen3 offer");
                $finish;
            end
        end
        if (RETRY==7 || RETRY==10) begin
            wait(state==RC_LOCK && gen==2); @(negedge clk); abort_cfg=1;
            wait(state==RC_EIOS); @(negedge clk); abort_cfg=0;
        end else wait(state==RC_CONFIG);
        offered=1;
        wait(in_l0); @(negedge clk);
        prior_changes=managed;
        if (!link_up || gen!=1) $fatal(1,"did not retain Gen1");
        if (RETRY==9) begin
            count_window=1;
            // A failed return to cached Gen3 still allows Gen2.
            target_speed=2; offered=3; train_again();
            wait(in_l0 && gen==2); @(negedge clk);
            target_speed=3; train_again();
            if (!rates[7] || rates[5:1]!=3) $fatal(1,"missing Gen3 wait at Gen2");
            wait(in_l0); @(negedge clk);
            if (gen!=2 || managed!=prior_changes+1) $fatal(1,"unexpected rate");
            while (elapsed_ns<203199992) @(negedge clk);
            if (elapsed_ns!=203199992) $fatal(1,"wrong clock boundary");
            train_again(); count_window=0;
            if (!rates[7] || rates[5:1]!=7) $fatal(1,"lost time across PCLK change");
            offered=7; wait(in_l0); @(negedge clk);
            if (gen!=3 || !link_up || managed!=prior_changes+2) $fatal(1,"Gen3 retry");
            $display("PASS 200 ms across Gen1, Gen2 and Recovery, final Gen3");
            $finish;
        end
        // A directed retrain still asserts speed_change (4.2.6.5).
        // For a failed ordinary upgrade keep the offer below Gen2
        // until 200 ms have elapsed or the partner offers Gen2 again.
        clocks=RETRY==1 ? 2 : RETRY==2 ? 12700000 : RETRY==3 ? 12699999 : 8;
        if (RETRY==4 || RETRY==6 || RETRY==8) target_speed=3;
        if (RETRY==5) target_speed=5;
        if (RETRY==10) target_speed=2;
        force_eq=RETRY==8;
        repeat(clocks-1) begin
            @(negedge clk);
            if (!in_l0 || !link_up) $fatal(1,"early autonomous retry");
        end
        train_again();
        if (state!=RC_LOCK || !rates[7] ||
            rates[5:1]!=((RETRY==4 || RETRY==5 || RETRY==8) ? 7 : RETRY==2 ? 3 : 1))
            $fatal(1,"Gen2 retry at %0d clocks, offered %b",clocks,rates[5:1]);
        force_eq=0;
        if (RETRY==5) begin
            offered=31; pause_grant=1;
            for (int rate=3;rate<=5;rate++) begin
                wait(in_l0); @(negedge clk);
                if (gen!=rate || !link_up) $fatal(1,"intermediate rate Gen%0d",gen);
                if (rate<5) wait(!in_l0);
            end
            if (dut.eq_done!=7 || managed!=prior_changes+3) $fatal(1,"missed intermediate EQ");
        end else begin
            if (RETRY!=3) offered=RETRY==4 || RETRY==8 ? 7 : 3;
            wait(in_l0); @(negedge clk);
            if (RETRY!=2 && RETRY!=4 && RETRY!=8) begin
                if (gen!=1) $fatal(1,"changed offer during Recovery");
                target_speed=2; train_again();
                if (!rates[7] || rates[5:1]!=3) $fatal(1,"retry remained blocked");
                offered=3;
                wait(in_l0); @(negedge clk);
            end
            if (gen!=target_speed || !link_up || managed!=prior_changes+1 || autonomous)
                $fatal(1,"directed retry result Gen%0d",gen);
        end
        $display("PASS speed retry %0d after %0d Gen1 clocks, final Gen%0d",RETRY,clocks,gen);
    endtask
    initial begin
        if (L1_GEN!=0) begin
            sleep_exchange(0,!CTL_TAIL,CTL_TAIL);
            if (CTL_TAIL) $display("PASS Gen%0d PM wait renewed by trailing Control SKP, then Recovery",L1_GEN);
            $finish;
        end
        if (IDLE_EXIT) begin
            restart();
            target_speed=3; dl_active=1; pause_grant=1;
            wait(in_l0 && gen==3); @(negedge clk);
            idle_ok=0; train_again();
            wait(state==RC_IDLE); @(negedge clk);
            repeat (508000) @(negedge clk);
            if (state!=RC_IDLE) $fatal(1,"short Recovery.Idle interval");
            @(negedge clk);
            repeat (7) begin
                if (!stop_stream || !link_up || request!=OS_DATA || state!=DIRECT_EXIT)
                    $fatal(1,"retry left Idle before EDS");
                @(negedge clk);
            end
            while (!finished) @(negedge clk);
            pause_grant=1; @(negedge clk); pause_grant=0;
            if (state!=RC_LOCK || !dut.force_exit || dut.idle_retries!=1)
                $fatal(1,"lost EIEOS or retry count");
            idle_ok=1; wait(in_l0);
            if (!link_up || gen!=3) $fatal(1,"failed to restore Gen3");
            $display("PASS Gen3 Recovery.Idle: 2 ms, EDS wait, EIEOS request, return to L0");
            $finish;
        end
        if (RETRY!=0) begin speed_retry(); $finish; end
        if (HISTORY) begin
            restart();
            train_again();
            wait(state==RC_CONFIG); offered=1;
            wait(in_l0); @(negedge clk); dl_active=1; target_speed=3;
            repeat(32) begin
                @(negedge clk);
                if (!in_l0) $fatal(1,"autonomous increase on a withdrawn rate");
            end
            train_again();
            if (state!=RC_LOCK || !rates[7] || rates[5:1]!=7)
                $fatal(1,"forgot earlier speed support");
            wait(state==RC_CONFIG); wait(state!=RC_CONFIG);
            if (state!=RC_IDLE) $fatal(1,"Gen1-only response entered Recovery.Speed");
            wait(in_l0); @(negedge clk);
            if (gen!=1 || |bw_event) $fatal(1,"unsupported speed selected");
            // Re-advertise the higher speed on the next directed exchange.
            offered=7; train_again();
            wait(state==RC_CONFIG); wait(state!=RC_CONFIG);
            if (state!=RC_EIOS) $fatal(1,"restored speed skipped Recovery.Speed");
            wait(in_l0); @(negedge clk);
            if (gen!=3 || !link_up) $fatal(1,"restored speed not negotiated");
            $display("PASS speed history: latest rate for autonomous, earlier support for Retrain");
            $finish;
        end
        if (POWER) begin
            sleep_exchange(0,0,0); sleep_exchange(0,1,0);
            sleep_exchange(1,0,0); sleep_exchange(1,1,0);
            sleep_exchange(0,0,1);
            $display("PASS L1 and L2/L3 Ready: early, delayed, missing and SKP+EIOS, link retention, restore");
            $finish;
        end
        if (TAIL) begin
            int eios;
            restart();
            target_speed=2; dl_active=1; pause_grant=1;
            wait(gen==2 && in_l0); @(negedge clk);
            // The TS monitor latches the first TS2 a clock after the
            // parser sees it. An EIOS can end on that same PIPE beat.
            recovery_req=1; @(negedge clk); recovery_req=0;
            wait(state==RC_CONFIG); @(negedge clk); first_pair=1;
            @(negedge clk); first_pair=0;
            if (state!=RC_CONFIG) $fatal(1,"first TS2 ignored before trailing EIOS");
            wait(in_l0); @(negedge clk);
            if (gen!=2) $fatal(1,"unwanted rate fallback");
            abort_cfg=1; recovery_req=1; @(negedge clk); recovery_req=0;
            wait(state==RC_EIOS); @(negedge clk); abort_cfg=0;
            while (state==RC_EIOS) begin
                if (finished && sent==OS_EIOS) eios++;
                @(negedge clk);
            end
            if (!tail_done || eios!=2 || state!=RC_WAIT) $fatal(1,"Gen2 EIOSQ %d",eios);
            wait(in_l0);
            if (gen!=1) $fatal(1,"failed speed abort");
            $display("PASS Gen2 first TS2 with EIOS, then abort before any TS2 and two EIOS before switching");
            $finish;
        end
        if (TIMING) begin
            quiet_window(0);
            quiet_window(1);
            $display("PASS Gen3: 4 ms RcvrCfg, 4680 and 16000 UI speed windows at fractional tick");
            $finish;
        end
        restart();
        idle_ok=0; train_again();
        wait(state==RC_IDLE);
        wait(state==RC_LOCK);
        wait(state==RC_IDLE);
        wait(state!=RC_IDLE);
        if (state!=DET_QUIET || link_up) $fatal(1,"unbounded idle retry");
        restart();
        train_again();
        wait(state==RC_CONFIG); offered=1;
        wait(in_l0); @(negedge clk); dl_active=1; target_speed=3;
        repeat(32) begin
            @(negedge clk);
            if (!in_l0) $fatal(1,"stale Data Rate Identifier");
        end
        restart();
        target_speed=3; dl_active=1; pause_grant=1;
        wait(gen==3 && in_l0); @(negedge clk);
        if (managed || autonomous!=1) $fatal(1,"hardware autonomous speed");
        peer_change=1; peer_auto=1; offered=3; recovery_req=1;
        @(negedge clk); recovery_req=0;
        wait(state==RC_LOCK); @(negedge clk);
        // A command during Recovery must not alter an ongoing TS exchange.
        target_speed=5;
        while (state==RC_LOCK || state==RC_CONFIG) begin
            if (rates[5:1]!=7) $fatal(1,"unstable rate mask");
            @(negedge clk);
        end
        peer_change=0; peer_auto=0;
        wait(gen==2 && in_l0); @(negedge clk);
        if (managed || autonomous!=2) $fatal(1,"peer autonomous speed");
        abort_cfg=1; recovery_req=1; @(negedge clk); recovery_req=0;
        wait(state==RC_EIOS); @(negedge clk); abort_cfg=0;
        wait(gen==1 && in_l0); @(negedge clk);
        if (managed!=1 || autonomous!=2) $fatal(1,"reliability downshift");
        // A negotiated downshift fails to get TS2 at Gen1. The original
        // Gen3 rate must be restored before any further negotiation.
        restart();
        target_speed=3; dl_active=1; pause_grant=1;
        wait(gen==3 && in_l0); @(negedge clk); target_speed=1;
        wait(gen==1 && state==RC_LOCK); @(negedge clk); abort_cfg=1;
        wait(state==RC_EIOS); @(negedge clk); abort_cfg=0;
        wait(in_l0); @(negedge clk);
        if (gen!=3 || managed!=1 || autonomous!=2 || !link_up)
            $fatal(1,"failed Gen1 negotiation did not return to Gen3");
        restart();
        target_speed=3; dl_active=1; pause_grant=1;
        wait(gen==3 && in_l0); @(negedge clk);
        pause_grant=0; idle_ok=0;
        train_again();
        wait(state==RC_IDLE && request==OS_DATA);
        repeat(5) @(negedge clk);
        hot_reset=1;
        repeat(3) @(negedge clk);
        if (!stop_stream || !link_up || request!=OS_DATA) $fatal(1,"late reset skipped EDS");
        pause_grant=1; @(negedge clk); pause_grant=0;
        if (state!=HOT_RESET || link_up || !control[0]) $fatal(1,"hot reset entry");
        acknowledge=1;
        repeat(4) @(negedge clk); acknowledge=0;
        repeat(12) @(negedge clk);
        if (state!=HOT_RESET || link_up) $fatal(1,"reset released while directed");
        hot_reset=0;
        for (int i=0;i<8 && state==HOT_RESET;i++) @(negedge clk);
        if (state!=DET_QUIET) $fatal(1,"lost earlier Hot Reset confirmation");
        $display("PASS recovery: bounded idle retry, new speed mask, late directed EDS and Hot Reset");
        $finish;
    end
    initial #(L1_GEN!=0 ? 1600000000 : RETRY==9 ? 270000000 : RETRY==2 || RETRY==3 ? 140000000 : 12000000) $fatal(1,"timeout state=%0d gen=%0d",state,gen);
endmodule
