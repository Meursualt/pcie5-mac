// Base 5.0 section 4.2.6. A single port trains one contiguous group.
// All times are measured on the selected PHY clock, including downshift.
module pcie_ltssm #(
    parameter int LANES=4, PIPE_WIDTH=32, MAX_GEN=5,
    parameter bit ROOT_PORT=0,
    parameter logic [7:0] LINK_NUMBER=0,
    parameter bit L1_100MS_TIMEOUT=0, ASYNC_DETECT=0
) (
    input  logic clk, rst_n, enable,
    input  logic [2:0] target_speed,
    input  logic retrain, link_disable, hot_reset, dl_active, recovery_req,
    input  logic received_dllp,
    output logic hold_dllp, preset_exchange, restore_eq, restart_eq,
    output logic [LANES*3-1:0] rx_preset_gen,
    input  logic disable_bypass, auto_speed_disable, extended_sync, force_eq, select_deemphasis,
    input  logic enter_compliance, modified_compliance, compliance_sos,
    input  logic [3:0] compliance_preset,
    input  logic [2:0] tx_margin,
    output logic [2:0] drive_margin,
    output logic [4*LANES-1:0] test_preset,
    output logic [LANES-1:0] jitter,
    output logic modified, sos,
    input  logic [LANES-1:0] loop_end,
    output logic [LANES-1:0] loop_noise,
    input  logic enter_sleep, enter_l2, wake_link, pm_rx_pending, framing_error,
    output logic got_eios, pclk_stop_ok,
    input  logic [4:0] pclk_rate, target_pclk,
    input  logic clock_request,
    input  logic [2:0] gen,
    input  logic pipe_ready, at_p1, detect_done,
    input  logic [LANES-1:0] detected, rx_elec_idle, rx_valid,
    input  logic [LANES-1:0] os_valid, inverted, ts2, link_pad, lane_pad, disable_pair,
    input  logic [LANES*4-1:0] os_kind, os_tail, run,
    input  logic [3:0] idles,
    input  logic [LANES*80-1:0] last_ts,
    input  logic set_start, finished, stream_paused, packet_start,
    input  logic [3:0] sent,
    input  logic [LANES-1:0] eq_accepted, setting_error,
    output logic request_eq, gen2_deemphasis,
    output logic [2:0] eq_event,
    output logic [1:0] enhanced_rx, bw_event,
    output logic [5:0] state,
    output logic [2:0] target_gen, proposed_gen,
    output logic [3:0] target_power,
    output logic detect,
    output logic [LANES-1:0] tx_enable, rx_polarity, rx_termination, active, l2_listen,
    output logic [4:0] link_width,
    output logic [3:0] lane_base,
    output logic reversed, link_up, in_l0, capture_data,
    output logic [LANES*3-1:0] seed_index,
    output logic clear_runs, disable_scramble, tx_precode,
    output logic [3:0] request,
    output logic [7:0] link_id, rates, control,
    output logic [LANES*8-1:0] lane_id,
    output logic [LANES-1:0] pad_link, pad_lane,
    output logic force_exit, reset_interval, stop_stream,
    output logic [2:0] eq_done,
    output logic [11:0] eq_status,
    output logic [1:0] retimers
);
    import pcie_pkg::*;
    localparam int B=PIPE_WIDTH/8;
    if (MAX_GEN<1 || MAX_GEN>5 || (MAX_GEN>=3 && ROOT_PORT && LINK_NUMBER>31))
        initial $fatal(1,"Invalid port capability");

    // Find all runs of length 1, 2, 4, 8 and 16. The least start
    // position wins ties. Every selected run must include an anchor.
    function automatic logic [LANES-1:0] widest(
        input logic [LANES-1:0] lanes, anchors, input logic [4:0] max_number);
        logic [LANES-1:0] fits, includes, starts, suffix, best;
        fits=lanes; includes=anchors; best=0;
        for (int w=1;w<=LANES;w*=2) begin
            starts=fits & includes;
            // Fill from the first start upward and cut off after w pins.
            suffix=starts | -starts;
            if (w==1 || (|starts && max_number>=5'(w-1))) best=suffix ^ (suffix<<w);
            fits=fits & (fits>>w);
            includes=includes | (includes>>w);
        end
        return best;
    endfunction
    function automatic logic [3:0] first(input logic [LANES-1:0] lanes);
        logic [15:0] bit0;
        bit0=16'(lanes) & -16'(lanes);
        return {|bit0[15:8],|(bit0 & 16'hf0f0),|(bit0 & 16'hcccc),|(bit0 & 16'haaaa)};
    endfunction

    logic [5:0] next, exit_to, idle_target;
    logic [LANES-1:0] present, exits, trained, preset_seen, pre_seen;
    logic [2:0] best_gen, fastest_seen, stable_gen, change_to, rate_cap;
    logic changed_rate;
    logic speed_change, failed, need_eq, wait_gen1, received, idle_seen, retry_blocked;
    logic bypass, initial_speed, hot_confirmed, disabled_exit;
    logic [LANES-1:0] lane_eios, disabled_seen;
    wire disabled_eios=|disabled_seen;
    logic limit_rates, use_initial, directed_steps;
    logic [2:0] pending_redo;
    wire [2:0] need_preset=~eq_done | pending_redo;
    logic [LANES-1:0] redo_peer, ec_nonzero;
    logic idle_sds;
    // A pending SDS can still be displaced while TxDataValid is low.
    wire sds_start=set_start && sent==OS_SDS;
    logic [LANES-1:0] accepts_bypass, disable_seen;
    logic [1:0] preamble;
    logic [10:0] count, post_count;
    logic [4:0] ts2_after_ts1;
    logic saw_ts1, count_after_ts1, count_full_ts;
    logic [7:0] idle_retries;
    logic idle_after_timeout;
    // Base 5.0 4.2.6.7.2. A PHY that cannot retain the 2.5 GT/s
    // ZRX-DC in L1 needs a 100 ms exit timer at Gen3 and above.
    // Board contract: elapsed time is 0.9847 to 1.0203 times nominal.
    // 63,500 nominal 16 ns ticks still cover 1 ms at the fast end.
    localparam MS=63500;
    localparam bit TIMED_L1=L1_100MS_TIMEOUT && MAX_GEN>=3;
    logic [21+int'(TIMED_L1):0] ticks;
    wire l1_expired=TIMED_L1 && gen>=3 && 23'(ticks)>=23'(100*MS);
    logic [23:0] quiet;
    logic [5:0] prescale;
    wire [6:0] step_time=7'd64>>pclk_rate;
    // Use the shorter possible period for minimum waits during handover.
    // Recovery.Speed also has a separate 1 ms deadline.
    wire speed_switch=state==RC_SPEED || state==LB_CHANGE;
    wire poll_switch=state==POLL_CHANGE || state==POLL_RETURN;
    logic [6:0] min_period, max_period;
    always @* begin
        min_period=step_time;
        max_period=step_time;
        if ((speed_switch || state==DET_QUIET) && clock_request && target_pclk>pclk_rate)
            min_period=7'd64>>target_pclk;
        if (state==RC_SPEED && target_pclk<pclk_rate) max_period=7'd64>>target_pclk;
    end
    wire [6:0] elapsed={1'b0,prescale}+min_period;
    // Reserve entry to RcvrLock and the first sampled TX word. A late
    // PclkChangeOk may already lengthen the next edge on a downclock.
    // 980 us at the slow end takes at most 999.894 us.
    wire speed_expired=quiet>24'd3920000-24'({max_period,1'b0});
    wire legacy=gen<3;
    wire in_eq=state>=EQ0 && state<=EQ3;
    wire at_idle=state==CFG_IDLE || state==RC_IDLE;
    wire driving=state==L0 || stop_stream;
    wire waiting_eios=state==PM_EIOS || state==PM_WAIT;
    wire in_detect=state<=DET_REPEAT;
    wire sent_ts=finished && (sent==OS_TS1 || sent==OS_TS2);
    wire sent_idle=finished && sent==OS_DATA;

    // A run is qualified per lane before any cross-lane reduction. This
    // allows the receivers to acquire symbol lock in different clock cycles.
    logic [LANES-1:0] poll_good, poll_cfg, offer, numbered, confirmed, complete;
    logic [LANES-1:0] lock_ok, speed_peer, speed_cfg, idle_cfg, ts_any, any_ts2;
    logic [LANES-1:0] ec0,ec1,ec2,ec3, no_extend, eq_flag, disable_scr;
    logic got_train, got_ts2, got_exit, peer_disable, peer_reset, reset_pair, peer_config;
    logic [LANES-1:0] skip, activity_seen;
    logic lock_speed, lock_width;
    logic [LANES-1:0] change_ts2;
    logic [LANES-1:0] new_ts, training;
    logic extend_training;
    logic [LANES-1:0] peer_request;
    logic [1:0] retimer_flags, reported_retimers;
    logic [2:0] peer_eq_request, seen_request;
    logic local_mismatch;
    logic [LANES-1:0] loop_request, loop_enhanced, loop_ts, seen_ts1, previous_enhanced;
    logic [LANES-1:0] previous_auto, width_auto;
    logic [2:0] loop_rate;
    logic loop_eq, loop_fast, loop_pattern;
    logic [4:0] shared_rates;
    wire high_rate=ROOT_PORT ? rate_cap>1 : MAX_GEN>1;
    // Align the event with the updated run and last_ts from the watcher.
    always_ff @(posedge clk) new_ts<=os_valid & training;
    wire [LANES-1:0] fresh_ts=new_ts & ts_any & active;
    // Tables 4-6/4-7: Symbol 5[7:6] is reserved during live reconfiguration.
    wire enhanced_training=MAX_GEN==5 && !link_up && state>=POLL_ACTIVE && state<=CFG_COMPLETE;

    // On a new TS1 last_ts still holds the preceding set. Only use the
    // saved field with a qualified pair on this lane (4.2.6.3.1, 4.2.6.10.1).
    always_ff @(posedge clk)
        for (int i=0;i<LANES;i++)
            if (os_valid[i] && training[i]) begin
                previous_enhanced[i]<=last_ts[80*i+46+:2]==1 && last_ts[80*i+37];
                previous_auto[i]<=last_ts[80*i+38];
            end

    // 4.2.6.3.6. Both 01 and 10 allow bypass. Keep the last complete
    // eight-set result on each Lane, including a TS2 at the Idle edge.
    for (genvar i=0;i<LANES;i++) begin : bypass_offer
        logic [6:0] previous;
        logic last_window;
        wire capable=^last_ts[80*i+46+:2];
        wire vote=last_ts[80*i+37] && capable && &previous;
        wire sample_ts2=new_ts[i] && any_ts2[i];
        always_ff @(posedge clk) begin
            if (sample_ts2) previous<={previous[5:0],capable};
            if (state==DET_QUIET) last_window<=0;
            else if (sample_ts2 && complete[i]) last_window<=vote;
        end
        assign accepts_bypass[i]=sample_ts2 && complete[i] ? vote : last_window;
    end
    always @* begin : qualify
        logic [79:0] t;
        logic [3:0] n, os, tail;
        logic addr, both_pad, agree, ts1, change, all_eight;
        logic [LANES-1:0] eios, received_ts2, eieos;
        logic [LANES-1:0] extend, speed, width_ok, disable_link, reset_link, hot_pair, configure;
        logic [LANES-1:0] one_retimer, two_retimers, eq3, eq4, eq5, supported[0:4];
        logic [LANES-1:0] observed, negotiated, request_eq;
        for (int i=0;i<LANES;i++) begin
            t=last_ts[80*i+:80]; n=run[4*i+:4]; os=os_kind[4*i+:4]; tail=os_tail[4*i+:4];
            ts1=!ts2[i]; change=t[39]; both_pad=link_pad[i] && lane_pad[i];
            addr=!link_pad[i] && t[15:8]==link_id;
            agree=addr && !lane_pad[i] && t[23:16]==lane_id[8*i+:8];
            all_eight=n>=8;
            ts_any[i]=n!=0;
            any_ts2[i]=n!=0 && ts2[i];
            poll_good[i]=all_eight && both_pad && (ts2[i] || !t[44] || t[42]);
            poll_cfg[i]=all_eight && both_pad && ts2[i];
            offer[i]=n>=2 && ts1 && !link_pad[i] && lane_pad[i] &&
                     (!ROOT_PORT || addr) && present[i];
            numbered[i]=n>=2 && ts1 && addr && !lane_pad[i] && t[23:21]==0 && present[i];
            confirmed[i]=agree && n>=2 && (ROOT_PORT ? ts1 : ts2[i]);
            width_auto[i]=active[i] && (previous_auto[i] || t[38]);
            complete[i]=agree && all_eight && ts2[i];
            speed_peer[i]=all_eight && ts1 && change;
            change_ts2[i]=active[i] && agree && change && any_ts2[i];
            speed_cfg[i]=change_ts2[i] && all_eight;
            idle_cfg[i]=complete[i] && (state!=RC_CONFIG || !change ||
                       (gen==1 && (!high_rate || t[37:34]==0)));
            lock_ok[i]=agree && all_eight && change==speed_change &&
                       (legacy || ts2[i] || t[49:48]==0);
            // Upstream Phase 1 may finish early after eight EC=00
            // sets. Phase 3 needs two (Base 5.0 4.2.6.4.2.2).
            ec0[i]=agree && ts1 && t[49:48]==0 && (state==EQ3 ? n>=2 : all_eight);
            ec1[i]=agree && ts1 && n>=2 && t[49:48]==1;
            ec2[i]=agree && ts1 && n>=2 && t[49:48]==2;
            ec3[i]=agree && ts1 && n>=2 && t[49:48]==3;
            no_extend[i]=!t[63];
            eq_flag[i]=legacy ? t[55] : t[63];
            redo_peer[i]=ts1 && all_eight && change && t[55];
            ec_nonzero[i]=agree && ts1 && all_eight && !change && t[49:48]!=0;
            disable_scr[i]=agree && any_ts2[i] && disable_pair[i];
            peer_request[i]=present[i] && both_pad && all_eight && ts1 && t[44] && !t[42];
            seen_ts1[i]=active[i] && ts1 && n!=0;
            loop_ts[i]=active[i] && ts1 && n>=2;
            loop_request[i]=loop_ts[i] && t[42];
            loop_enhanced[i]=MAX_GEN==5 && loop_request[i] && previous_enhanced[i] &&
                             t[47:46]==1 && t[37];
            extend[i]=new_ts[i] && loop_ts[i] && t[50];
            speed[i]=agree && all_eight && change && (gen>1 || (high_rate && |t[37:34]));
            width_ok[i]=agree && n!=0 && ((!speed_change && !change) ||
                        (gen==1 && (!high_rate || t[37:34]==0)));
            one_retimer[i]=t[44];
            two_retimers[i]=t[45];
            request_eq[i]=active[i] && complete[i] && t[55];
            eq3[i]=t[53:52]==0;
            eq4[i]=t[53:52]==2;
            eq5[i]=t[53:52]==1;
            disable_link[i]=loop_ts[i] && t[41];
            reset_link[i]=loop_ts[i] && t[40];
            // A retained TS1 pair can outlive its last reception across
            // SKP. Only a fresh TS1 on this Lane renews the 2 ms timer.
            hot_pair[i]=new_ts[i] && reset_link[i] && agree;
            configure[i]=ts1 && (state==RC_CONFIG ?
                (all_eight && !agree && (!change || (gen==1 && (!high_rate || t[37:34]==0)))) :
                (n>=2 && lane_pad[i]));
            eios[i]=os==OS_EIOS || tail==OS_EIOS;
            training[i]=os==OS_TS1 || os==OS_TS2;
            received_ts2[i]=os==OS_TS2 && !inverted[i];
            eieos[i]=os==OS_EIEOS;
            skip[i]=os==OS_SKP || os==OS_CTL || tail==OS_SKP || tail==OS_CTL;
            for (int j=0;j<5;j++) supported[j][i]=t[33+j];
        end
        // Reduce independent lane events together. A lane that did not
        // participate in training must not affect the negotiated link.
        observed=active & os_valid;
        negotiated=active & complete & ~trained;
        extend_training=|extend;
        lock_speed=|(active & speed);
        lock_width=|(active & width_ok);
        retimer_flags={|(negotiated & two_retimers),|(negotiated & one_retimer)};
        peer_eq_request[0]=ROOT_PORT && gen>=3 && |(request_eq & eq3);
        peer_eq_request[1]=ROOT_PORT && MAX_GEN>=4 && gen>=3 && |(request_eq & eq4);
        peer_eq_request[2]=ROOT_PORT && MAX_GEN>=5 && gen>=3 && |(request_eq & eq5);
        peer_disable=|disable_link;
        peer_reset=|reset_link;
        reset_pair=|hot_pair;
        peer_config=|(active & configure);
        lane_eios=observed & eios;
        // A single lane can witness the partner EIOS (4.2.6.5).
        got_eios=|lane_eios || (idle_seen && (state==PM_EXIT || waiting_eios));
        got_train=|(observed & training);
        got_ts2=|(observed & received_ts2);
        got_exit=|(observed & eieos);
        for (int j=0;j<5;j++) shared_rates[j]=j<MAX_GEN && &(~active | supported[j]);
    end

    // Linkwidth.Accept echoes only offers for the chosen Link. Keep
    // the echo stable while the watcher collects the numbered TS1 pair.
    wire [7:0] selected_link=state==CFG_WIDTH_START ? last_ts[80*first(offer)+8+:8] : link_id;
    logic [LANES-1:0] echoed;
    wire [LANES-1:0] matching, changed_number, pair_ts1, pair_ts2, zero_lane;
    wire [LANES-1:0] lane_bit[0:4];
    for (genvar i=0;i<LANES;i++) begin : received_number
        wire [7:0] number=last_ts[80*i+16+:8];
        wire pair=present[i] && run[4*i+:4]>=2;
        assign pair_ts1[i]=pair && !ts2[i];
        assign pair_ts2[i]=pair && ts2[i];
        assign matching[i]=offer[i] && last_ts[80*i+8+:8]==selected_link;
        assign zero_lane[i]=number==0;
        for (genvar j=0;j<5;j++) assign lane_bit[j][i]=number[j];
        logic [5:0] previous;
        wire [5:0] current=lane_pad[i] || !ts_any[i] ? 6'd32 : {1'b0,number[4:0]};
        always_ff @(posedge clk)
            if (state!=CFG_LANE_WAIT && next==CFG_LANE_WAIT) previous<=current;
        assign changed_number[i]=pair_ts1[i] && previous!=current;
    end
    always_ff @(posedge clk) begin
        if (state==CFG_WIDTH_START) echoed<=matching;
        else if (state==CFG_WIDTH_ACCEPT) echoed<=echoed | matching;
    end

    // Sections 4.2.6.3.2 and 4.2.6.3.3. A silent receiver must not
    // split initial downstream numbering. Once lane numbers arrive,
    // use a continuous group including received 0 or the largest number.
    logic [LANES-1:0] group;
    always @* begin : choose_group
        logic [LANES-1:0] eligible, high, upper, lower, both;
        logic [4:0] largest;
        eligible=numbered & (state==CFG_LANE_ACCEPT ? active : echoed);
        // Check both outcomes of the upper bit in parallel, retaining ties.
        upper=eligible & lane_bit[4];
        largest[4]=|upper;
        high=largest[4] ? upper : eligible;
        for (int j=3;j>0;j-=2) begin
            upper=high & lane_bit[j];
            lower=high & lane_bit[j-1];
            both=high & (lane_bit[j] & lane_bit[j-1]);
            largest[j]=|upper;
            largest[j-1]=|upper ? |both : |lower;
            high=|upper ? (|both ? both : upper) : (|lower ? lower : high);
        end
        group=ROOT_PORT && state==CFG_WIDTH_ACCEPT ?
              widest(offer | (present & ~pair_ts1),offer,31) :
              widest(eligible,zero_lane | high,largest);
    end
    // The selected pins form one run. Isolate its ends to compare
    // Lane numbers without adding a population count to the selector.
    wire [LANES-1:0] low_pin=group & ~(group<<1);
    wire [LANES-1:0] high_pin=group & ~(group>>1);
    wire [4:0] low_num, high_num;
    for (genvar j=0;j<5;j++) begin : ends
        assign low_num[j]=|(low_pin & lane_bit[j]);
        assign high_num[j]=|(high_pin & lane_bit[j]);
    end
    wire next_reversed=!ROOT_PORT && low_num>high_num;
    wire all_pad= &((link_pad & lane_pad & pair_ts1) | ~present);
    wire changed=|changed_number && |(pair_ts1 & ~link_pad);
    wire numbers_ready=changed || (ROOT_PORT ? &(confirmed | ~active) : |pair_ts2);
    wire [2:0] common=max_rate(shared_rates);
    // 4.2.6.5. Autonomous changes follow the latest offer. A software
    // Retrain may probe an earlier speed, even if the Link stays put.
    wire [2:0] peer_cap=ROOT_PORT && retrain ? fastest_seen : best_gen;
    wire [2:0] capped=peer_cap<target_speed ? peer_cap : target_speed;
    wire directed_change=ROOT_PORT && retrain && fastest_seen>1 && target_speed!=gen;
    wire [2:0] step_up=gen<3 ? 3 : gen+1'b1;
    wire need_lower=gen>capped && capped>=3 && !eq_done[capped-3];
    wire direct_gen5=bypass && !disable_bypass;
    wire [2:0] desired=need_lower ? 1 : direct_gen5 && capped==5 ? 5 :
                    (capped>step_up && gen<5) ? step_up : capped;
    // Section 6.11. A directed retrain must still set speed_change.
    // Freeze the lower offer for that exchange if an ordinary upgrade
    // failed. Changes needed for equalization are exempt (4.2.3).
    logic [2:0] attempted;
    logic [29:0] retry_time;
    logic [2:0] retry_cap;
    // Include every rate on the selected path. A cached Gen5 setup
    // may coexist with untrained Gen3 and Gen4 after bypass.
    wire [4:0] steps=rate_mask(capped) & ~(rate_mask(desired)>>1);
    wire for_eq=|(steps[4:2] & ~eq_done) || (capped>=3 && (retrain || directed_steps) && force_eq);
    wire rate_limited=ROOT_PORT && retry_time>30'(step_time) && desired>gen &&
                      desired>retry_cap && !for_eq;
    wire [2:0] goal=rate_limited ? gen : desired;
    // Advertise the continuous run of cached rates. Include the first
    // untrained rate only from its EQ starting speed (4.2.3).
    wire [2:0] eq_limit=!eq_done[0] ? (gen<3 ? 3 : 2) :
                        !eq_done[1] ? (gen==3 ? 4 : 3) :
                        !eq_done[2] && gen!=4 ? 4 : 5;
    wire [2:0] peer_limit=direct_gen5 && target_speed==5 && (gen<3 || gen==5) ? 5 :
                          target_speed<eq_limit ? target_speed : eq_limit;
    // Polling and initial lane numbering announce every supported speed.
    // Freeze the selected mask through each TS2 and Recovery exchange.
    wire apply_cap=state==CFG_COMPLETE || state==RC_LOCK || state==RC_CONFIG || in_eq;
    wire [2:0] advertise=ROOT_PORT && apply_cap ? rate_cap : MAX_GEN[2:0];
    wire [4:0] tx_rates=rate_mask(advertise);
    // In Configuration.Complete and Recovery.RcvrCfg only previously
    // assigned lanes matter. Their TS2 check can run during lane selection.
    wire active_ts1=|(ts_any & ~ts2 & active);
    wire active_ts2=|(any_ts2 & active);
    // Start the skew allowance at the first usable proposal. A peer
    // may spend much longer than this sending Link/PAD before numbering.
    wire sizing=state==CFG_WIDTH_ACCEPT || state==CFG_LANE_ACCEPT;
    wire rx_first=state==POLL_ACTIVE ? |(ts_any & present) :
                  state==POLL_CONFIG ? |(any_ts2 & present) : sizing ? |group : active_ts2;
    wire settled=post_count>=(legacy ? 2 : 34);
    wire all_trained= &((trained | idle_cfg) | ~active);
    // Section 4.2.6.4.4. Only a lane with eight matching speed TS2s
    // supplies the rate and Autonomous Change / De-emphasis bits.
    logic standard_seen, preset_valid;
    logic [5:0] saved_offer;
    logic [3:0] saved_lane;
    logic [21:0] preset_deadline;
    wire [LANES-1:0] speed_ready;
    wire [LANES-1:0] rate_match;
    wire [LANES-1:0] eq_ts2=speed_cfg & eq_flag;
    wire [LANES-1:0] presets=preset_seen | (eq_ts2 & rate_match);
    wire target_preset=preset_valid || |rx_preset_gen;
    wire [LANES-1:0] standard=speed_cfg & ~eq_flag;
    wire got_standard=|(standard & rate_match);
    wire have_offer=standard_seen || |preset_seen;
    wire select_offer=!have_offer && |speed_cfg;
    // Decode each candidate while selecting the first qualifying TS2.
    // A standard TS2 takes precedence over an EQ TS2 on any lane.
    wire [5:0] ts2_rates[0:LANES-1];
    wire [2:0] lane_rate[0:LANES-1];
    localparam int INDEX=LANES>1 ? $clog2(LANES) : 1;
    wire [INDEX-1:0] first_offer=INDEX'(first(|standard ? standard : speed_cfg));
    wire [3:0] source_lane=select_offer ? 4'(first_offer) : saved_lane;
    wire [5:0] speed_offer=select_offer ? ts2_rates[first_offer] : saved_offer;
    wire [2:0] agreed=select_offer ? lane_rate[first_offer] : max_rate(saved_offer[4:0] & tx_rates);
    // Freeze the first qualified offer. A later run can replace the
    // preset or precoding request only for that same negotiated rate.
    wire [LANES-1:0] pre_next;
    for (genvar i=0;i<LANES;i++) begin : rx_preset
        assign ts2_rates[i]=last_ts[80*i+33+:6];
        assign lane_rate[i]=max_rate(ts2_rates[i][4:0] & tx_rates);
        assign rate_match[i]=lane_rate[i]==agreed;
        wire take=speed_change && eq_ts2[i] && agreed>=3 && rate_match[i];
        assign rx_preset_gen[3*i+:3]=take ? agreed : 0;
        assign pre_next[i]=take ? (legacy ? last_ts[80*i+48] : last_ts[80*i+56]) : pre_seen[i];
    end
    wire speed_ok=got_standard || standard_seen || &(presets | ~active) ||
                  (|preset_seen && ticks[21:0]>=preset_deadline);
    // A software-directed EP can first advertise a rate in this Recovery
    // (4.2.3). Once eight TS2s qualify it, send a full EQ TS2 response.
    wire new_preset=ROOT_PORT && state==RC_CONFIG && speed_change && (have_offer || |speed_cfg) &&
                    agreed>proposed_gen && agreed>=3 && need_preset[agreed-3];
    wire speed_sent=!new_preset && |(speed_ready & (LANES'(1)<<source_lane));
    wire tx_after_rx=received && finished && sent==OS_TS2;
    // The first block to end after the partner's Idle may be partial.
    // Wait through the next full Idle block. An EDS uses its last DW.
    wire sent_enough_idle=legacy ? post_count>=11'(16-B) : post_count!=0 && !stream_paused;
    wire idle_complete=!idle_after_timeout && idles[3] && idle_seen && sent_idle &&
                       sent_enough_idle && preamble==0;
    wire eq_ready= &(eq_accepted | ~active) && (gen==3 || &(no_extend | ~active));
    // After autonomous EQ the EP still waits for the first downstream
    // DLLP if the RP withdrew Gen3+ during Recovery (4.2.3, 4.2.6.4.1).
    wire initial_eq=initial_speed && !retry_blocked && capped>=3 && gen!=capped;
    assign hold_dllp=ROOT_PORT ? initial_eq : initial_speed;
    wire local_direct=ROOT_PORT && (hot_reset || link_disable);
    // Skip autonomous speed changes on the way to Disabled or Hot Reset.
    wire role_speed=ROOT_PORT && !local_direct && !retry_blocked && !rate_limited &&
                    (dl_active || initial_eq) &&
                    capped!=gen && best_gen>1 && (initial_speed || directed_steps || !auto_speed_disable);
    assign preset_exchange=speed_change && proposed_gen>=3 && need_preset[proposed_gen-3];
    assign restore_eq=gen>=3 && eq_done[gen-3] && !use_initial;
    wire wait_all= &(exits | ~present);
    wire exit_timeout=ticks>=24*MS;
    // Base 5.0 Table 4-16. Count quarter-nanoseconds independently of
    // the state timeout so a mid-tick activity restarts the entire window.
    wire [23:0] quiet_next=quiet+24'(clock_request ? max_period : step_time);
    wire watch_skp=state==L0 || state==PM_WAIT;
    // Table 4-16 time windows need margin. UI counts track the PHY.
    wire [23:0] quiet_limit=watch_skp ? 520192 :
        state==RC_CONFIG ? (gen==1 ? 2048 : gen==2 ? 1024 : 16256000) :
        failed ? (gen==1 ? 3200 : gen==2 ? 12800 : gen==3 ? 8000 : gen==4 ? 4000 : 2000) :
                 (gen==1 ? 2048 : gen==2 ? 1024 : gen==3 ? 2340 : gen==4 ? 1170 : 585);
    wire exit_seen=gen==1 ? |(rx_valid & ~rx_elec_idle & active) : got_exit;
    // A shared Table 4-16 window needs activity from every configured
    // lane in L0 and RcvrCfg. Recovery.Speed instead waits for silence
    // on all lanes, so any relevant reception restarts that window.
    wire per_lane=watch_skp || state==RC_CONFIG;
    wire [LANES-1:0] seen_now=activity_seen | (os_valid & (watch_skp ? skip : training));
    wire activity=per_lane ? &(seen_now | ~active) : failed ? exit_seen : got_train;
    always_ff @(posedge clk) begin
        if (!rst_n || state!=next || !per_lane || activity) activity_seen<=0;
        else activity_seen<=seen_now;
    end
    wire inferred_idle=!activity && quiet_next>=quiet_limit;
    // The first TS2 may precede EIOS on the same PIPE beat. The
    // consecutive-run monitor reflects that TS2 one clock later.
    wire speed_abort=(gen>1 || changed_rate) && !received && !active_ts2 && !got_ts2 &&
                     (got_eios || inferred_idle);
    wire fallback=state!=RC_CONFIG || speed_abort;
    wire [2:0] negotiated_rate=fallback ? (changed_rate ? stable_gen : 3'd1) : agreed;
    wire enter_speed=state!=RC_EIOS && next==RC_EIOS;
    wire enter_idle=state!=next && (next==CFG_IDLE || next==RC_IDLE);
    wire negotiated_speed=next==RC_EIOS && !fallback;
    // Base 5.0 4.2.6.3.5 and 4.2.6.4.4. Any configured Lane suffices.
    // all_trained guarantees the lowest active pin has a qualifying
    // window on this visit, including one completed on the exit edge.
    wire [INDEX-1:0] sample_lane=INDEX'(lane_base);
    logic [4:0] saved_rates;
    always_ff @(posedge clk)
        if (idle_cfg[sample_lane]) saved_rates<=ts2_rates[sample_lane][4:0];
    wire [4:0] idle_rates=idle_cfg[sample_lane] ? ts2_rates[sample_lane][4:0] : saved_rates;
    // Resolve both peer rate vectors before the state transition.
    localparam logic [4:0] CAPS=rate_mask(MAX_GEN[2:0]);
    wire [2:0] advert=negotiated_speed ? max_rate(speed_offer[4:0] & CAPS) : max_rate(idle_rates & CAPS);
    // At lane agreement (4.2.6.3.3.1) all selected lanes have a TS1
    // pair. Only two clear samples on each lane indicate management.
    wire peer_auto=|width_auto;
    logic local_auto, width_repair;
    logic [1:0] speed_event;
    logic [4:0] old_width;
    always_ff @(posedge clk) begin
        if (!rst_n) rate_cap<=MAX_GEN[2:0];
        else if (state!=CFG_COMPLETE && next==CFG_COMPLETE) rate_cap<=target_speed;
        else if (state!=RC_LOCK && !in_eq && next==RC_LOCK)
            rate_cap<=state==RC_SPEED && use_initial ? change_to :
                      speed_change || limit_rates ? proposed_gen : peer_limit;
        if (state==L0) local_auto<=role_speed && !retrain && !directed_steps;
        if (enter_speed)
            speed_event<=negotiated_rate==gen ? 0 : !fallback && (local_auto || speed_offer[5]) ? 2 : 1;
        if (state!=CFG_WIDTH_START && next==CFG_WIDTH_START) begin
            old_width<=link_width;
            width_repair<=state==RC_LOCK && exit_timeout;
        end
    end
    // Decode each event in its own transition branch. Events and next
    // then share the same priority and the final disable override.
    logic width_changed, leaving_speed;
    assign bw_event=!ROOT_PORT || !link_up ? 2'b00 :
                    leaving_speed ? speed_event :
                    width_changed ? (width_repair || !peer_auto ? 2'b01 : 2'b10) : 2'b00;
    wire [2:0] next_rate=change_to;

    assign in_l0=state==L0;
    assign stop_stream=state==RC_EXIT || state==PM_EXIT || state==DIRECT_EXIT;
    // Keep receiving through local EIOSQ and the wait for the peer.
    // Earlier data on a slower lane can still be in the deskew buffer.
    assign capture_data=driving || waiting_eios || at_idle ||
                        state==CFG_COMPLETE || state==RC_CONFIG ||
                        (state==RC_LOCK && link_up && !(&(ts_any | ~active)));
    wire wake_received=|(~rx_elec_idle & l2_listen);
    // Retain both sources until every lane acknowledges P1/P2. Local
    // requests can precede L2 receiver arming (Base 5.0 4.2.6.7-8).
    wire l1_exit=|(~rx_elec_idle & active);
    logic exit_pending, local_pending;
    wire local_wake=wake_link || local_pending;
    wire stay_idle=rst_n && state==next && (state==L1_IDLE || state==L2_IDLE);
    always_ff @(posedge clk) begin
        local_pending<=stay_idle && local_wake;
        exit_pending<=stay_idle && (state==L1_IDLE ? exit_pending || l1_exit :
                                    ticks>=4 && (exit_pending || wake_received));
    end
    // Downstream assigns Lane 0 to the lowest configured pin. Upstream
    // listens on every pin that could become Lane 0 after a new Detect.
    assign l2_listen=ROOT_PORT ? active & -active : '1;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) rx_termination<='0;
        else if (ROOT_PORT || next==DET_QUIET || next==L2_IDLE || next==DISABLED)
            rx_termination<='1;
        else if (state==CFG_COMPLETE && next==CFG_IDLE) rx_termination<=active;

    // Sample the acknowledgement of P2 on a running clock. The grant
    // stays stable while the external clock manager removes PCLK.
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) pclk_stop_ok<=0;
        else pclk_stop_ok<=state==L2_IDLE && next==L2_IDLE && ticks>=4 && pipe_ready;
    // A Linkwidth.Start TS1 can finish after entry to Disabled. Allow
    // its tail in count and still send 16 full Disable TS1s (4.2.6.9).
    localparam logic [10:0] DISABLE_SETS=11'd17;
    wire disable_sent=count>=DISABLE_SETS+(gen==2 ? 11'd2 : 11'd1);
    // An EIOS can be recognized after four bytes. Allow the remaining
    // 12 ns at Gen3 (less at other rates) and 8 ns to reach idle.
    localparam logic [23:0] EIOS_DELAY=24'd82; // 20.5 ns nominal
    wire disabled_idle=state==DISABLED && disable_sent &&
                       (gen==1 ? disabled_eios || got_eios : disabled_eios && quiet>=EIOS_DELAY);
    // Only Gen1 provides reliable RxElecIdle entry. Allow the two input
    // synchronizer stages to refill after PIPE completes a rate change.
    logic [2:0] gen1_samples;
    always_ff @(posedge clk) begin
        if (!rst_n || gen!=1 || state==L2_IDLE || state==L2_WAKE) gen1_samples<=0;
        else if (pipe_ready || gen1_samples[1]) gen1_samples<={gen1_samples[1:0],1'b1};
    end
    // A Beacon or incoming Polling TS1 can stay active until we transmit.
    // P1 requires idle both ways. A PHY offering asynchronous detection
    // can probe in P2 after returning through P0 at Gen1 (PIPE 5.1 8.9).
    logic [LANES-1:0] idle_q, wake_detect;
    // During Gen1 settling, retain a new carrier only on its own lane.
    wire [LANES-1:0] carrier=(wake_detect | (gen1_samples[2] ? idle_q : '0)) & ~rx_elec_idle;
    wire async_wake=ASYNC_DETECT && gen1_samples[1] && |carrier;
    logic p2_probe;
    always_ff @(posedge clk) begin
        if (!rst_n || !enable || !ASYNC_DETECT) wake_detect<='0;
        else if (state==L2_IDLE || state==L2_WAKE) wake_detect<='1;
        else if (state!=DET_QUIET) wake_detect<='0;
        else if (gen1_samples[1]) wake_detect<=carrier;
        // Keep P2 through retries. A persistent carrier alone cannot
        // trigger another probe before the next Quiet timeout.
        p2_probe<=rst_n && ASYNC_DETECT && enable && in_detect && (p2_probe ||
                  (gen1_samples[1] && !at_p1 && !(&rx_elec_idle) && next==DET_ACTIVE));
    end
    wire gen1_settled=!wait_gen1 || ticks>=MS || state!=DET_QUIET;
    wire enter_p1=gen1_samples[1] && gen1_settled && &rx_elec_idle;
    wire detect_power=(in_detect || disabled_idle) && (at_p1 || enter_p1);
    wire [2:0] requested_gen, test_gen;
    assign target_gen=in_detect || disabled_idle || state==POLL_RETURN ? 3'd1 :
                      state==LB_CHANGE ? loop_rate : state==POLL_CHANGE ? test_gen :
                      state==RC_SPEED ? next_rate : gen;
    assign detect=state==DET_ACTIVE || state==DET_REPEAT;
    // A RcvrLock TS2 cannot mask EIOS or silence on entry to RcvrCfg.
    // RcvrCfg also qualifies the run against more rate fields (4.2.6.4.4).
    assign clear_runs=~|{state==next,next==CFG_LANE_ACCEPT,next==CFG_COMPLETE,
                         next==RC_IDLE,next==CFG_IDLE};
    // The registered parser reports the previous transfer. Reset on
    // its first in-state TS2 before another EIEOS can start (4.2.4.3).
    wire interval_state=state==RC_CONFIG || (!legacy && state==CFG_COMPLETE);
    logic interval_sample, interval_seen;
    always_ff @(posedge clk) begin
        interval_sample<=interval_state;
        interval_seen<=interval_sample && (interval_seen || got_ts2);
    end
    assign reset_interval=(interval_state && interval_sample && got_ts2 && !interval_seen) ||
                          (state==(ROOT_PORT ? EQ2 : EQ3) && extend_training);

    assign target_power=(state==L2_IDLE && ticks>=4) || state==L2_WAKE || (p2_probe && in_detect) ? 4'd3 :
                        detect_power || state==L1_IDLE ? 4'd2 : 4'd0;
    // In Hot Reset count starts with the final complete TS1, then the
    // EIOSQ at the current rate (Base 5.0 4.2.4.3 and 4.2.6.11).
    wire hot_release=ROOT_PORT && (hot_confirmed || reset_pair) ?
                     !hot_reset : ticks>=2*MS && !reset_pair;
    wire ts2_sent=finished && sent==OS_TS2;
    wire response_window=state==POLL_ACTIVE || state==POLL_CONFIG ||
                         state==CFG_COMPLETE || state==RC_CONFIG;
    wire response_sent=state==POLL_ACTIVE ? finished && sent==OS_TS1 : ts2_sent;
    wire config_complete=all_trained && tx_after_rx && post_count>=15;
    wire [5:0] eq_complete=loop_eq ? LB_ENTRY : RC_LOCK;
    wire [5:0] eq_timeout=loop_eq ? LB_ENTRY : RC_EIOS;
    wire can_try_idle=!legacy && idle_retries!=8'hff;
    logic loop_from_config;
    // A bad Phase 2 result is reported once on the following RC_CONFIG.
    // The downstream port records the requested rate for software.
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            gen2_deemphasis<=0; enhanced_rx<=0; eq_event<=0;
            local_mismatch<=0; request_eq<=0; seen_request<=0;
        end else begin
            if (state==DET_QUIET || (ROOT_PORT && state==RC_CONFIG))
                gen2_deemphasis<=select_deemphasis;
            else if (!ROOT_PORT && state==RC_CONFIG && speed_change && speed_ok)
                gen2_deemphasis<=speed_offer[5];
            if (next==DET_QUIET || next==HOT_RESET || next==DISABLED ||
                loop_from_config || next==LB_ENTRY)
                enhanced_rx<=0;
            else if (enhanced_training && |fresh_ts)
                enhanced_rx<=last_ts[80*first(fresh_ts)+46+:2];
            eq_event<=0;
            if (state==RC_CONFIG) begin
                seen_request<=seen_request | peer_eq_request;
                eq_event<=peer_eq_request & ~seen_request;
            end else seen_request<=0;
            local_mismatch<=state==RC_LOCK && (local_mismatch || |(setting_error & active));
            if (next!=RC_CONFIG) request_eq<=0;
            else if (state==RC_LOCK && gen>=3 && !ROOT_PORT &&
                     (local_mismatch || |(setting_error & active))) begin
                request_eq<=1;
                eq_event<=3'b001<<(gen-3);
            end
        end
    end
    wire [3:0] test_lane=first(|loop_enhanced ? loop_enhanced : loop_request);
    wire [79:0] loop_ts1=last_ts[80*test_lane+:80];
    wire [2:0] common_loop=max_rate(loop_ts1[37:33] & rate_mask(MAX_GEN[2:0]));
    wire loop_detected=|loop_enhanced || (|loop_request && !(|(seen_ts1 & ~loop_request)));
    assign loop_noise=state==LB_ACTIVE && loop_eq && loop_pattern ? present & ~active : '0;
    always_ff @(posedge clk) begin
        if (!rst_n || next==DET_QUIET) begin
            loop_eq<=0; loop_fast<=0; loop_pattern<=0; loop_rate<=1;
        end else if (loop_from_config) begin
            loop_rate<=common_loop;
            loop_eq<=|loop_enhanced;
            loop_pattern<=loop_ts1[45];
            loop_fast<=loop_ts1[44] && !(|loop_enhanced);
        end else if (state==RC_IDLE && idle_target==LB_ENTRY) loop_fast<=loop_ts1[44];
    end
    wire forced, passive, from_peer;
    logic force_on_entry;
    logic [LANES-1:0] qualified;
    // The first valid Gen1 sample after a rate change has no trusted
    // predecessor. Only a Lane that sent EIOS proves an early restart.
    wire [LANES-1:0] prior_idle=gen1_samples[2] ? idle_q : disabled_seen;
    wire leave_idle=(disabled_eios || got_eios) && gen1_samples[1] &&
                    |(active & prior_idle & ~rx_elec_idle);
    wire [LANES-1:0] polling_match=qualified | (state==POLL_CONFIG ? poll_cfg : poll_good);
    logic test_entry;
    wire forced_test=enter_compliance && force_on_entry;
    wire test_exit=forced ? (!enter_compliance || (!ROOT_PORT && got_eios)) :
                   passive && |(present & idle_q & ~rx_elec_idle);
    logic leave_test;
    wire restore_pattern=enter_compliance && !from_peer && test_entry;
    logic [LANES*3-1:0] previous_seed;
    logic [LANES-1:0] previous_polarity;
    wire recovery_entry=next==RC_LOCK && (state==RC_EXIT || state==PM_EXIT || state==PM_EIOS ||
                                          state==L1_IDLE || state==PM_WAIT);
    pcie_compliance #(.LANES(LANES),.MAX_GEN(MAX_GEN)) settings(
        .*,.start(test_entry),.in_poll(state==POLL_ACTIVE),.poll_config(state==POLL_CONFIG));
    always_ff @(posedge clk) begin
        idle_q<=rx_elec_idle;
        if (!rst_n || state!=POLL_ACTIVE) force_on_entry<=enter_compliance;
        // The peer may start sending TS1 while this port is finishing
        // its sixteen TS2s following a delayed polarity correction.
        if (!rst_n || state!=next || (state!=POLL_ACTIVE && state!=POLL_CONFIG)) qualified<=0;
        else qualified<=polling_match;
        if (!rst_n || state!=POLL_COMPLIANCE) leave_test<=0;
        else if (test_exit) leave_test<=1;
        if (!rst_n || next==POLL_ACTIVE) drive_margin<=0;
        // Base 5.0 4.2.6.4.1. Keep the sampled value across internal
        // visits to RcvrLock, including the one after changing speed.
        else if (test_entry || recovery_entry) drive_margin<=tx_margin;
        if (!rst_n || in_l0) begin
            for (int i=0;i<LANES;i++) begin
                previous_seed[i*3+:3]<=rst_n && active[i] ? seed_index[i*3+:3] : 3'(i);
                previous_polarity[i]<=rst_n && active[i] && rx_polarity[i];
            end
        end
    end
    always @* begin
        idle_target=RC_IDLE;
        if (ROOT_PORT ? link_disable : peer_disable) idle_target=DISABLED;
        else if (ROOT_PORT ? hot_reset : peer_reset) idle_target=HOT_RESET;
        else if (|loop_request) idle_target=LB_ENTRY;
        else if (peer_config) idle_target=CFG_WIDTH_START;
    end
    always_ff @(posedge clk) begin
        if (!rst_n || state!=RC_IDLE) idle_sds<=0;
        else if (sds_start) idle_sds<=1;
        if (!rst_n || next==DET_QUIET || (next==L0 && !legacy) || (in_l0 && packet_start))
            idle_retries<=0;
        else if ((at_idle || state==DIRECT_EXIT) && next==RC_LOCK)
            idle_retries<=legacy ? 8'hff : idle_retries+1'b1;
        if (!rst_n) idle_after_timeout<=0;
        else if (!at_idle) idle_after_timeout<=(next==RC_IDLE || next==CFG_IDLE) && !config_complete;
        if (!rst_n) exit_to<=DET_QUIET;
        else if (at_idle && next==DIRECT_EXIT)
            exit_to<=state==RC_IDLE && idle_target!=RC_IDLE ? idle_target : RC_LOCK;
        if (!rst_n || state!=HOT_RESET) hot_confirmed<=0;
        else if (reset_pair) hot_confirmed<=1;
        // Keep arrival detection immediate. Count only sets starting
        // after reception, including TS2s already seen in Lanenum.Accept.
        if (!rst_n || state!=next) count_full_ts<=0;
        else if (set_start) count_full_ts<=received || rx_first;
        if (!rst_n || state!=RC_CONFIG) begin
            saw_ts1<=0; ts2_after_ts1<=0; count_after_ts1<=0;
        end else begin
            if (active_ts1) saw_ts1<=1;
            if (set_start) count_after_ts1<=saw_ts1 || active_ts1;
            if (ts2_sent && count_after_ts1 && ts2_after_ts1<16) ts2_after_ts1<=ts2_after_ts1+1'b1;
        end
        if (!rst_n || state!=DISABLED) begin disabled_seen<=0; disabled_exit<=0; end
        else begin
            disabled_seen<=disabled_seen | lane_eios;
            if (leave_idle) disabled_exit<=1;
        end
    end

    always_ff @(posedge clk) begin
        if (!rst_n || state!=RC_CONFIG) begin
            // Missing lanes are neutral. Require a target-rate preset
            // before changing the previous precoding decision.
            standard_seen<=0; preset_seen<=0; preset_valid<=0; pre_seen<='1;
        end else begin
            if (got_standard) standard_seen<=1;
            if (select_offer) begin saved_lane<=source_lane; saved_offer<=speed_offer; end
            if (!(|preset_seen) && |presets)
                preset_deadline<=ticks[21:0]+22'(MS)+22'(prescale!=0);
            preset_seen<=presets;
            preset_valid<=target_preset;
            pre_seen<=pre_next;
        end
    end
    // Start on the same Lane that qualifies the eight-TS2 offer. A
    // short run on another Lane must not advance this Lane's response.
    // Count only whole TS2s after the peer's first speed-change TS2.
    // Sample when the first word transfers, including after PIPE pauses.
    for (genvar i=0;i<LANES;i++) begin : response
        logic started;
        logic [6:0] sent_count;
        assign speed_ready[i]=started && sent_count>=(legacy ? 31 : 127);
        always_ff @(posedge clk) begin
            if (!rst_n || state!=RC_CONFIG) begin started<=0; sent_count<=0; end
            else begin
                if (change_ts2[i] && set_start) started<=1;
                if (new_preset || (legacy && finished && sent==OS_EIEOS)) sent_count<=0;
                else if (started && ts2_sent && !(&sent_count)) sent_count<=sent_count+1'b1;
            end
        end
    end

    wire [5:0] sleep_target=enter_l2 ? L2_IDLE : L1_ENTRY;
    // A pending 8b/10b cut is a known fault. In L0 and PM_EXIT
    // block EIOS launch while earlier data retires.
    wire force_recovery=|{got_train,!legacy && got_exit,inferred_idle,recovery_req,
                          legacy && pm_rx_pending};
    wire pm_abort=received || force_recovery;
    // A brief 8b/10b disturbance can clear before the partner EIOS.
    // Retain a 128b/130b framing failure through the entire handshake.
    wire pm_complete=&{got_eios,!pm_rx_pending,!force_recovery,legacy || !received};
    // Base 5.0 4.2.6.2.2. Center (1,2] ms on 1.5 ms. Count the old
    // period through clock_switched so waiting to switch costs no error.
    wire poll_idle_done=pipe_ready && ticks>=93750;
    // A state change that replaces a training set takes effect at its
    // boundary. Electrical idle and PHY handshakes have their own exits.
    always @* begin
        next=state; restart_eq=0; loop_from_config=0;
        test_entry=0; width_changed=0; leaving_speed=0;
        case (state)
            DET_QUIET: if (enable && pipe_ready && &rx_termination && gen1_settled &&
                         (ticks>=12*MS || (at_p1 && !(&rx_elec_idle)) || async_wake)) next=DET_ACTIVE;
            DET_ACTIVE: if (detect_done) begin
                if (&detected) next=POLL_ACTIVE;
                else if (|detected) next=DET_WAIT;
                else next=DET_QUIET;
            end
            DET_WAIT: if (ticks>=12*MS) next=DET_REPEAT;
            DET_REPEAT: if (detect_done) next=detected==present ? POLL_ACTIVE : DET_QUIET;
            POLL_ACTIVE: begin
                if (forced_test) next=requested_gen==1 ? POLL_COMPLIANCE : POLL_CHANGE;
                else if (sent_ts && enter_compliance) next=requested_gen==1 ? POLL_COMPLIANCE : POLL_EIOS;
                else if (sent_ts && count>=1023 && &(polling_match | ~present)) next=POLL_CONFIG;
                else if (sent_ts && exit_timeout) begin
                    if (wait_all && |(polling_match & present) && post_count>=1023)
                        next=POLL_CONFIG;
                    else if (from_peer || !wait_all)
                        next=requested_gen==1 ? POLL_COMPLIANCE : POLL_EIOS;
                    else next=DET_QUIET;
                end
                test_entry=|{next==POLL_EIOS,next==POLL_CHANGE,next==POLL_COMPLIANCE};
            end
            POLL_CONFIG: begin
                if (tx_after_rx && post_count>=15 && |(polling_match & present)) next=CFG_WIDTH_START;
                else if (ticks>=48*MS) next=DET_QUIET;
            end
            CFG_WIDTH_START: begin
                if (ROOT_PORT ? link_disable : peer_disable) next=DISABLED;
                else if (sent_ts && loop_detected) begin
                    loop_from_config=enable;
                    if (common_loop!=gen) next=LB_EIOS;
                    else if (|loop_enhanced) next=ROOT_PORT ? EQ1 : EQ0;
                    else next=LB_ENTRY;
                end
                else if (sent_ts && |offer) next=CFG_WIDTH_ACCEPT;
                else if (exit_timeout) next=DET_QUIET;
            end
            CFG_WIDTH_ACCEPT: begin
                if (all_pad) next=DET_QUIET;
                else if (sent_ts && |group && ((ROOT_PORT ? offer : group)==present || settled))
                    next=CFG_LANE_WAIT;
                else if (ticks>=2*MS) next=DET_QUIET;
            end
            CFG_LANE_WAIT: begin
                if (all_pad) next=DET_QUIET;
                else if (sent_ts && numbers_ready) next=CFG_LANE_ACCEPT;
                else if (ticks>=2*MS) next=DET_QUIET;
            end
            CFG_LANE_ACCEPT: begin
                if (all_pad) next=DET_QUIET;
                else if (sent_ts && &(confirmed | ~active)) begin
                    next=CFG_COMPLETE;
                    width_changed=link_width!=old_width;
                end
                // The partner can reassign the same pins in the other order.
                else if (sent_ts && settled && |group && (group!=active || next_reversed!=reversed))
                    next=CFG_LANE_WAIT;
                else if (ticks>=2*MS) next=DET_QUIET;
            end
            CFG_COMPLETE: begin
                if (config_complete) next=CFG_IDLE;
                else if (ticks>=2*MS) next=can_try_idle ? CFG_IDLE : DET_QUIET;
            end
            CFG_IDLE, RC_IDLE: begin
                if (state==RC_IDLE && idle_target!=RC_IDLE)
                    next=!legacy && (idle_sds || sds_start) ? DIRECT_EXIT : idle_target;
                else if (idle_complete) next=L0;
                // A timeout after SDS must end the data stream with
                // EDS before restarting training with EIEOS.
                else if (ticks>=2*MS) next=idle_retries==8'hff ? DET_QUIET :
                                              legacy ? RC_LOCK : DIRECT_EXIT;
            end
            DIRECT_EXIT: if (stream_paused) next=exit_to;
            L0: begin
                // A valid PM_Request_Ack can share a beat with a framing error.
                // Restart negotiation after Recovery (Base 5.0, 4.2.2.3.4, 5.2).
                if (enter_sleep && !force_recovery) next=PM_EXIT;
                else if (|{role_speed,retrain,hot_reset,link_disable,got_eios,force_recovery}) next=RC_EXIT;
            end
            PM_EXIT: begin
                if (stream_paused) next=force_recovery ? RC_LOCK : PM_EIOS;
                else if (force_recovery) next=RC_EXIT;
            end
            PM_EIOS: begin
                if (sent==OS_EIEOS) next=RC_LOCK;
                else if (finished && sent==OS_EIOS && (gen!=2 || count!=0))
                    next=pm_complete ? sleep_target : PM_WAIT;
            end
            // The initiator keeps RX in P0 until the other end has sent
            // its EIOS. A broken negotiation restarts through Recovery.
            PM_WAIT: begin
                if (pm_complete) next=sleep_target;
                // Allow 16 ns to sample TxElecIdle, 8 ns to settle and
                // 20 ns in idle after the EIOSQ (Base 5.0 Table 8-7).
                else if (pm_abort && ticks>=3) next=RC_LOCK;
            end
            L1_ENTRY: if (ticks>=4) next=L1_IDLE;
            L1_IDLE: if (pipe_ready && (gen==1 || ticks>=3) &&
                        (l1_expired || local_wake || retrain || hot_reset || link_disable || l1_exit || exit_pending))
                next=RC_LOCK;
            L2_IDLE: if (pipe_ready && ticks>=4) begin
                if (wake_received || exit_pending || (ROOT_PORT && local_wake)) next=DET_QUIET;
                else if (!ROOT_PORT && local_wake) next=L2_WAKE;
            end
            // The Endpoint keeps sending Beacon until the partner drives
            // the Link (Base 5.0 4.2.6.8.2). Leave P2 only after it stops.
            L2_WAKE: if (wake_received) next=DET_QUIET;
            RC_EXIT: if (stream_paused) next=RC_LOCK;
            RC_LOCK: begin
                if (gen>=3 && (need_eq || (!ROOT_PORT && &(ec_nonzero | ~active)))) begin
                    next=ROOT_PORT ? EQ1 : EQ0;
                    // Eight nonzero-EC TS1s can also start Phase 0 after
                    // a plain speed return restored the final FIR taps.
                    restart_eq=eq_done[gen-3] && (gen==stable_gen || !need_eq);
                end else if (sent_ts && &(lock_ok | ~active) &&
                         (!extended_sync || count>=1023)) next=RC_CONFIG;
                else if (exit_timeout) begin
                    if (lock_speed) next=RC_CONFIG;
                    else if (gen>1 || changed_rate) next=RC_EIOS;
                    else if (lock_width) next=CFG_WIDTH_START;
                    else next=DET_QUIET;
                end
            end
            RC_CONFIG: begin
                if (peer_config && ts2_sent && ts2_after_ts1>=15) next=CFG_WIDTH_START;
                else if (speed_abort) next=RC_EIOS;
                else if (speed_change && speed_ok && speed_sent && ts2_sent &&
                         (gen>1 || agreed>1)) next=RC_EIOS;
                else if (config_complete) next=RC_IDLE;
                else if (ticks>=48*MS) next=can_try_idle ? RC_IDLE : DET_QUIET;
            end
            RC_EIOS: if (finished && sent==OS_EIOS && (gen!=2 || count!=0)) next=RC_WAIT;
            RC_WAIT: begin
                if (idle_seen || got_eios || (gen==1 && &(rx_elec_idle | ~active)) ||
                    inferred_idle) next=RC_SPEED;
                else if (ticks>=48*MS) next=DET_QUIET;
            end
            RC_SPEED: begin
                // Base 5.0 4.2.6.4.3: hold idle for 6 us or 800 ns.
                // Allow one 16 ns tick for the last EIOS to reach the
                // next TxDataValid edge.
                if (speed_expired) next=DET_QUIET;
                else if (pipe_ready && ticks>(failed ? 381 : 51)) begin
                    next=RC_LOCK;
                    leaving_speed=1;
                end
            end
            EQ0: begin
                if (sent_ts && &(ec1 | ~active)) next=EQ1;
                else if (ticks>=12*MS) next=eq_timeout;
            end
            EQ1: begin
                if (ROOT_PORT && sent_ts && &(ec1 | ~active)) next=EQ2;
                else if (!ROOT_PORT && sent_ts && &(ec2 | ~active)) next=EQ2;
                else if (!ROOT_PORT && sent_ts && &(ec0 | ~active)) next=eq_complete;
                else if (ticks>=(ROOT_PORT ? 24*MS : 12*MS)) next=eq_timeout;
            end
            EQ2: begin
                if (sent_ts && (ROOT_PORT ? &(ec3 | ~active) : eq_ready && &(ec2 | ~active)))
                    next=EQ3;
                else if (ticks>=(ROOT_PORT ? 32*MS : 24*MS)) next=eq_timeout;
            end
            EQ3: begin
                if (sent_ts && (ROOT_PORT ? eq_ready && &(ec3 | ~active) : &(ec0 | ~active)))
                    next=eq_complete;
                else if (ticks>=(ROOT_PORT ? 24*MS : 32*MS)) next=eq_timeout;
            end
            HOT_RESET: if (finished && sent==OS_EIOS && (gen!=2 || count==2)) next=DET_QUIET;
            DISABLED: if (disable_sent) begin
                if (ROOT_PORT ? !link_disable : disabled_exit || leave_idle ||
                    (!disabled_eios && !got_eios && ticks>=2*MS)) next=DET_QUIET;
            end
            POLL_EIOS: if (finished && sent==OS_EIOS) next=POLL_CHANGE;
            POLL_CHANGE: if (poll_idle_done) next=POLL_COMPLIANCE;
            POLL_COMPLIANCE: if ((leave_test || test_exit) && finished)
                next=forced || gen!=1 ? POLL_DRAIN : POLL_ACTIVE;
            POLL_DRAIN: if (finished && sent==OS_EIOS && count>=7) next=POLL_RETURN;
            POLL_RETURN: if (poll_idle_done) next=POLL_ACTIVE;
            LB_EIOS: if (finished && sent==OS_EIOS && (gen!=2 || count!=0)) next=LB_CHANGE;
            // Leave one tick for the first valid idle sample (4.2.6.10.1).
            LB_CHANGE: if (pipe_ready && ticks>2*MS) begin
                if (loop_eq) next=ROOT_PORT ? EQ1 : EQ0;
                else next=LB_ENTRY;
            end
            LB_ENTRY: begin
                if (loop_fast || (legacy && &(rx_valid | ~active)) ||
                    (!legacy && &(loop_ts | ~active) && (!loop_eq || |loop_request))) next=LB_ACTIVE;
            end
            LB_ACTIVE: if (|(loop_end & active)) next=LB_EXIT;
            // The first valid PCLK edge can trail entry by 16 ns.
            // Allow that tick before the 2 ms idle (Base 4.2.6.10.3).
            LB_EXIT: if (ticks>2*MS) next=DET_QUIET;
            default: next=DET_QUIET;
        endcase
        if (!enable) begin
            next=DET_QUIET; restart_eq=0;
            test_entry=0; width_changed=0; leaving_speed=0;
        end
    end

    always @* begin
        link_width=$countones(active);
        lane_base=first(active);
        for (int i=0;i<LANES;i++)
            lane_id[8*i+:8]=loop_eq ? 8'(i) :
                reversed ? 8'(lane_base+link_width-(i+1)) : 8'(i-lane_base);
        tx_enable=active;
        pad_link=~active;
        pad_lane=~active;
        control=0;
        rates={speed_change && (state==RC_CONFIG || state==RC_LOCK),1'b0,tx_rates,1'b0};
        if (MAX_GEN>1 && ((state==RC_CONFIG && ROOT_PORT) || (state==RC_LOCK && !ROOT_PORT)))
            rates[6]=select_deemphasis;
        if (enhanced_training && !disable_bypass && (!ROOT_PORT || target_speed==5))
            control[7:6]=2'b01;
        request=OS_TS1;
        case (state)
            DET_QUIET,DET_ACTIVE,DET_WAIT,DET_REPEAT,RC_WAIT,RC_SPEED,
            PM_WAIT,L1_ENTRY,L1_IDLE,L2_IDLE,L2_WAKE,POLL_CHANGE,POLL_RETURN,LB_CHANGE,LB_EXIT: tx_enable='0;
            POLL_ACTIVE,POLL_CONFIG: begin
                tx_enable=state==POLL_ACTIVE && forced_test ? '0 : present;
                pad_lane='1; pad_link='1;
                if (state==POLL_CONFIG) request=OS_TS2;
            end
            CFG_WIDTH_START,CFG_WIDTH_ACCEPT: begin
                tx_enable=present;
                pad_lane='1;
                if (ROOT_PORT) pad_link='0;
                else if (state==CFG_WIDTH_START) pad_link='1;
                else pad_link=~(echoed | matching);
            end
            CFG_LANE_WAIT,CFG_LANE_ACCEPT: tx_enable=present;
            CFG_COMPLETE,RC_CONFIG: request=OS_TS2;
            CFG_IDLE,RC_IDLE: begin
                if (state==RC_IDLE && local_direct && !idle_sds) control[1:0]={link_disable,!link_disable};
                else request=preamble==2 ? OS_CTL : preamble==1 ? OS_SDS : OS_DATA;
            end
            L0,RC_EXIT,PM_EXIT,DIRECT_EXIT: request=OS_DATA;
            // Only registered events can change the first outgoing word.
            // A fault sampled with that word retains the complete EIOSQ.
            PM_EIOS: request=!legacy && (received || framing_error || got_train || got_exit) ?
                             OS_EIEOS : OS_EIOS;
            RC_EIOS,POLL_EIOS,POLL_DRAIN,LB_EIOS: request=OS_EIOS;
            LB_ENTRY: begin pad_lane='1; pad_link='1; end
            LB_ACTIVE: tx_enable=active | loop_noise;
            HOT_RESET: if (count==0) control[0]=1; else request=OS_EIOS;
            DISABLED: begin
                control[1]=1;
                if (count>=DISABLE_SETS) request=OS_EIOS;
                if (disable_sent) tx_enable='0;
            end
            POLL_COMPLIANCE: begin request=OS_PATTERN; tx_enable=present; end
            default: ;
        endcase
    end

    // Link Status 2 holds the last completed Gen1 negotiation across
    // Detect and Hot Reset. Each lane contributes its first qualified run.
    always_ff @(posedge clk) begin
        if (state!=CFG_COMPLETE) begin
            reported_retimers<=0; disable_seen<=0;
        end else begin
            reported_retimers<=reported_retimers | retimer_flags;
            disable_seen<=disable_seen | disable_scr;
        end
        if (!rst_n) retimers<=0;
        else if (MAX_GEN>=4 && gen==1 && state==CFG_COMPLETE && next==CFG_IDLE)
            retimers<=reported_retimers | retimer_flags;
    end

    always_ff @(posedge clk) begin : status
        if (!rst_n || next==DET_QUIET) begin
            bypass<=0; initial_speed<=ROOT_PORT;
        end else begin
            if (state==CFG_COMPLETE && next==CFG_IDLE && !link_up) begin
                if (!ROOT_PORT) initial_speed<=advert>=3;
                if (MAX_GEN==5) bypass<=!disable_bypass && (!ROOT_PORT || target_speed==5) &&
                    &(accepts_bypass | ~active);
            end else if (ROOT_PORT ? (state==L0 && (gen==capped || retry_blocked)) : received_dllp)
                initial_speed<=0;
        end
    end
    for (genvar k=0;k<3;k++) begin : equalization_status
        always_ff @(posedge clk)
            if (!rst_n || next==DET_QUIET) eq_status[4*k+:4]<=0;
            // Loopback clears prior results on entry without reporting
            // phase successes for the single Lane under test (4.2.6.4.2).
            else if (gen==3+k && state!=next)
                case (next)
                    EQ0, EQ1: if (next==EQ0 || state!=EQ0) eq_status[4*k+:4]<=0;
                    EQ2: if (!loop_eq) eq_status[4*k+1]<=1;
                    EQ3: if (!loop_eq) eq_status[4*k+2]<=1;
                    RC_LOCK: if (state==EQ3 || state==EQ1)
                        eq_status[4*k+:4]<=state==EQ3 ? 4'hf : 4'h3;
                    RC_EIOS: if (in_eq) eq_status[4*k]<=1;
                    default: ;
                endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state<=DET_QUIET;
            prescale<=0; ticks<=0; quiet<=0; count<=0; post_count<=0;
            received<=0; idle_seen<=0; trained<=0;
        end else begin
            state<=next;
            if (state!=next) begin
                prescale<=0; ticks<=0; quiet<=0; count<=0; post_count<=0;
                received<=next==PM_WAIT && pm_abort; trained<=0;
                idle_seen<=(next==RC_WAIT && (idle_seen || got_eios)) ||
                           ((|{next==RC_EIOS,next==PM_EXIT,next==PM_EIOS,next==PM_WAIT}) && got_eios);
            end else begin
                if (state==RC_SPEED || (state==DISABLED && disabled_eios && quiet<EIOS_DELAY)) quiet<=quiet_next;
                else if (activity) quiet<=0;
                else if (!inferred_idle && (watch_skp || state==RC_CONFIG || state==RC_WAIT))
                    quiet<=quiet_next;
                prescale<=elapsed[5:0];
                if (elapsed[6] && !(&ticks)) ticks<=ticks+1'b1;
                if (state==HOT_RESET && !ROOT_PORT && reset_pair) begin
                    prescale<=0; ticks<=0;
                end
                // A trailing TS2 after an abort is not the first Gen2 EIOS.
                if (sent==request && !(&count) &&
                    ((sent_ts && (state!=HOT_RESET || hot_release)) || (finished && sent==OS_EIOS)))
                    count<=count+1'b1;
                if (at_idle) begin
                    if (idles!=0) idle_seen<=1;
                    if (idle_seen && sent_idle && post_count<32)
                        post_count<=legacy ? post_count+11'(B) : 11'd1;
                end else begin
                    if (waiting_eios) received<=pm_abort;
                    else if (sizing) received<=rx_first;
                    else if (rx_first) received<=1;
                    if (sizing && !rx_first) post_count<=0;
                    else if (state==RC_CONFIG && finished && sent==OS_EIEOS) post_count<=0;
                    else if ((response_window ? count_full_ts && response_sent : received && sent_ts) &&
                             !(&post_count))
                        post_count<=post_count+1'b1;
                    if ((state==RC_EIOS || state==PM_EXIT || waiting_eios) && got_eios) idle_seen<=1;
                    trained<=trained | idle_cfg;
                end
            end
        end
    end

    // Start on return to L0, counting quarter-nanoseconds through
    // later Recovery visits. A new peer offer can lift the cap early.
    always_ff @(posedge clk) begin
        if (!rst_n || next==DET_QUIET) begin
            attempted<=0; retry_time<=0; retry_cap<=MAX_GEN[2:0];
        end else begin
            if (next==L0) attempted<=0;
            else if (state==L0 && next==RC_EXIT)
                attempted<=(role_speed || directed_change) && goal>gen && !for_eq ? goal : 0;
            // A lower negotiated rate can itself fail before reaching L0.
            else if (&{enter_speed,fallback,gen>stable_gen,gen<attempted})
                attempted<=gen;
            if (next==L0 && gen<attempted) begin
                retry_time<=30'(200*MS*64);
                retry_cap<=attempted-1'b1;
            end else if (retry_time!=0) begin
                retry_time<=retry_time>30'(min_period) ? retry_time-30'(min_period) : 0;
                if ((state==RC_LOCK || state==RC_CONFIG) && |fresh_ts && common>retry_cap)
                    retry_cap<=common;
            end
        end
    end

    // Recovery may negotiate the same rate, or fall back to Gen1 while
    // the original L0 rate was higher. Rate comparison loses that history.
    always_ff @(posedge clk) begin
        if (!rst_n || next==DET_QUIET || next==CFG_WIDTH_START || next==RC_IDLE || next==L0)
            changed_rate<=0;
        else if (leaving_speed) changed_rate<=!failed;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            present<=0; active<=0; exits<=0; rx_polarity<=0;
            link_id<=LINK_NUMBER; reversed<=0; seed_index<=0;
            best_gen<=1; fastest_seen<=1; stable_gen<=1; proposed_gen<=1; change_to<=1;
            wait_gen1<=0; speed_change<=0; failed<=0; need_eq<=0;
            retry_blocked<=0; link_up<=0; disable_scramble<=0; tx_precode<=0;
            pending_redo<=0; limit_rates<=0; use_initial<=0; directed_steps<=0;
            eq_done<=0; force_exit<=0; preamble<=0;
        end else if (next==DET_QUIET) begin
            // Rate may already request Gen1 while the PHY is still changing.
            if (state!=DET_QUIET) wait_gen1<=gen!=1 || ((speed_switch || poll_switch) && !pipe_ready) ||
                (state==DISABLED && !gen1_samples[1]);
            present<=0; active<=0; exits<=0; rx_polarity<=0;
            link_id<=LINK_NUMBER; reversed<=0; seed_index<=0;
            best_gen<=1; fastest_seen<=1; stable_gen<=1; proposed_gen<=1; change_to<=1;
            speed_change<=0; failed<=0; need_eq<=0; retry_blocked<=0;
            pending_redo<=0; limit_rates<=0; use_initial<=0; directed_steps<=0;
            link_up<=0; disable_scramble<=0; tx_precode<=0;
            eq_done<=0; force_exit<=0; preamble<=0;
        end else begin
            if (state==DET_ACTIVE && detect_done) begin
                present<=detected;
                active<=detected;
            end
            if (state==POLL_ACTIVE) exits<=exits | ~rx_elec_idle;
            // A lane may first show its complemented identifier in TS2.
            if (state==POLL_ACTIVE || state==POLL_CONFIG)
                rx_polarity<=rx_polarity | (os_valid & inverted & present);
            if (restore_pattern) rx_polarity<=previous_polarity;
            if (next==POLL_ACTIVE && state!=POLL_ACTIVE) begin exits<=0; rx_polarity<=0; end
            if (state==CFG_WIDTH_START && next==CFG_WIDTH_ACCEPT && !ROOT_PORT)
                link_id<=selected_link;
            if (loop_from_config) begin
                active<=|loop_enhanced ? (LANES'(1)<<test_lane) : loop_request;
                link_id<=LINK_NUMBER;
            end
            if (state!=CFG_LANE_WAIT && next==CFG_LANE_WAIT) begin
                active<=group;
                reversed<=next_reversed;
            end
            if (state==CFG_COMPLETE && next==CFG_IDLE) begin
                link_up<=1;
                // A qualifying pair can precede the last TS2 by many sets.
                disable_scramble<=legacy && &(disable_seen | disable_scr | ~active);
            end
            if (test_entry || loop_from_config)
                for (int i=0;i<LANES;i++)
                    seed_index[3*i+:3]<=restore_pattern ? previous_seed[3*i+:3] : 3'(i);
            else if (state==CFG_COMPLETE && next==CFG_IDLE && !link_up)
                for (int i=0;i<LANES;i++) seed_index[3*i+:3]<=lane_id[8*i+:3];
            if (negotiated_speed || (config_complete && (next==CFG_IDLE || next==RC_IDLE))) begin
                best_gen<=advert;
                if (advert>fastest_seen) fastest_seen<=advert;
            end
            // L2/L3 Ready precedes platform power removal. Hold LinkUp
            // until Detect, disable or reset actually takes the link down.
            if (next==HOT_RESET || next==DISABLED ||
                loop_from_config || next==LB_ENTRY) link_up<=0;
            if (next==L0) stable_gen<=gen;
            if (state==L0 && (capped==gen || retry_blocked || rate_limited)) directed_steps<=0;
            if (state==L0 && next==RC_EXIT) begin
                speed_change<=role_speed || directed_change;
                limit_rates<=goal>=3 && (role_speed || retrain);
                proposed_gen<=goal;
                if (retrain) begin
                    retry_blocked<=0;
                    // A retry cap can hold us at the current rate. Only
                    // a planned intermediate step authorizes another Recovery.
                    directed_steps<=ROOT_PORT && !rate_limited && goal!=capped;
                end
            end
            if (state==RC_LOCK && (|(speed_peer & active) || (lock_speed && next==RC_CONFIG))) begin
                speed_change<=1;
                if (!ROOT_PORT) proposed_gen<=common;
                // EQ TS2 uses prior support since Detect, capped by our
                // RcvrLock offer. Received TS2s decide the actual speed.
                else if (!speed_change) proposed_gen<=fastest_seen<rate_cap ? fastest_seen : rate_cap;
                if (!ROOT_PORT && |(redo_peer & active)) pending_redo<='1;
            end
            if (new_preset && ts2_sent) proposed_gen<=agreed;
            if (next==L0) begin limit_rates<=0; pending_redo<=0; end
            if (next==CFG_WIDTH_START || enter_speed || enter_idle) speed_change<=0;
            // Width upconfiguration is not advertised. Only the lanes
            // of the last configured link can participate on re-entry.
            if (link_up && state!=CFG_WIDTH_START && next==CFG_WIDTH_START) present<=active;
            if (enter_speed) begin
                failed<=fallback;
                change_to<=negotiated_rate;
                if (fallback) retry_blocked<=1;
                use_initial<=!fallback && agreed>=3 &&
                    (ROOT_PORT ? need_preset[agreed-3] : target_preset);
                if (!fallback && agreed==5 && target_preset)
                    tx_precode<=&pre_next;
            end
            // Sample Perform Equalization on entry to Recovery, including L1 exit (4.2.6.4.1).
            if (recovery_entry) begin
                need_eq<=ROOT_PORT && force_eq && target_speed==gen && gen>=3;
                // Redo belongs to this target even if the peer moves first.
                // Restore cached settings if it ultimately offers a lower rate.
                pending_redo<=ROOT_PORT && force_eq &&
                    (target_speed==step_up || (gen<3 && direct_gen5 && target_speed==5)) ?
                    3'd1<<(target_speed-3) : 0;
            end
            // An EP without an EQ TS2 waits for eight nonzero-EC TS1s
            // in RcvrLock, even if a previous attempt timed out (4.2.6.4.1).
            if (leaving_speed) need_eq<=use_initial;
            if (in_eq) begin
                need_eq<=0;
                if (next==RC_LOCK) eq_done[gen-3]<=1;
            end
            if (state!=next && |{next==RC_LOCK,next==CFG_WIDTH_START,state==LB_CHANGE,state==DIRECT_EXIT})
                force_exit<=gen>1;
            else if (finished && sent==OS_EIEOS) force_exit<=0;
            if (enter_idle) preamble<=legacy ? 0 : gen==3 ? 1 : 2;
            else if (at_idle && preamble!=0 && finished && (sent==OS_CTL || sent==OS_SDS))
                preamble<=preamble-1'b1;
        end
    end
endmodule
