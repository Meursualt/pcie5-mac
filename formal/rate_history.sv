// Base 5.0 4.2.6.3.5 and 4.2.6.4.4. Work at the TS watcher's
// interface. Each pin can complete a different window on any edge.
module proof_rate_history #(localparam int N=4) (
    input logic clk, set_start, finished,
    input logic [2:0] gen,
    input logic [N-1:0] ts2, link_pad, lane_pad,
    input logic [4*N-1:0] run,
    input logic [80*N-1:0] last_ts
);
    import pcie_pkg::*;
    always_comb begin
        assume(gen>=1 && gen<=5);
        for (int i=0;i<N;i++) assume(run[4*i+:4]<=8);
    end
    for (genvar rp=0;rp<2;rp++) begin : role
        wire [5:0] state;
        wire [N-1:0] active;
        wire [7:0] link_id;
        wire [8*N-1:0] lane_id;
        pcie_ltssm #(.LANES(N),.ROOT_PORT(rp)) dut(
            .clk,.rst_n(1'b1),.enable(1'b1),.wake_link('0),.retrain('0),.hot_reset('0),.link_disable('0),
            .at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready(1'b1),.clock_request(1'b0),.target_pclk('0),
            .pclk_rate('0),.gen,.rx_elec_idle('0),.active,.state,.link_id,.lane_id,
            .target_speed(3'd5),.dl_active('0),.recovery_req('0),.received_dllp('0),
            .disable_bypass('0),.auto_speed_disable('0),.extended_sync('0),.force_eq('0),
            .select_deemphasis('0),.enter_compliance('0),.modified_compliance('0),.compliance_sos('0),
            .compliance_preset('0),.tx_margin('0),.loop_end('0),.pm_rx_pending(1'b0),.framing_error(1'b0),
            .enter_sleep('0),.enter_l2('0),
            .detect_done('0),.detected('0),.rx_valid('0),.os_valid('0),.inverted('0),.ts2,
            .link_pad,.lane_pad,.disable_pair('0),.os_kind('0),.os_tail('0),.run,
            .idles('0),.last_ts,.set_start,.finished,.stream_paused('0),.packet_start('0),
            .sent(state==CFG_LANE_ACCEPT ? OS_TS1 : OS_TS2),.eq_accepted('0),.setting_error('0));

        wire cfg=state==CFG_COMPLETE;
        wire window=cfg || state==RC_CONFIG;
        wire [N-1:0] numbered, good;
        logic [4:0] rates;
        logic [1:0] low;
        always_comb begin
            low=0;
            for (int i=N-1;i>=0;i--) if (active[i]) low=2'(i);
            rates=last_ts[80*low+33+:5];
        end
        for (genvar i=0;i<N;i++) begin : pin
            wire [79:0] t=last_ts[80*i+:80];
            wire change=t[39] && (gen!=1 || (|t[37:34] && (!rp || dut.rate_cap>1)));
            assign numbered[i]=active[i] && ts2[i] && !link_pad[i] && !lane_pad[i] &&
                               t[23:8]=={lane_id[8*i+:8],link_id};
            assign good[i]=numbered[i] && run[4*i+:4]==8 && (cfg || !change);
        end

        // Enter from Lanenum.Accept or RcvrLock, or start locally before
        // the first qualified Lane with arbitrary transmit count and timer.
        logic tracking=0;
        wire enter=|active && state!=dut.next && (dut.next==CFG_COMPLETE || dut.next==RC_CONFIG);
        wire watch=window && |active && (tracking || !dut.trained);
        wire stay=watch && state==dut.next;
        logic [N-1:0] seen=0;
        logic [4:0] saved;
        wire [4:0] latest=good[low] ? rates : saved;
        wire [2:0] offer=latest[4] ? 5 : latest[3] ? 4 : latest[2] ? 3 : latest[1] ? 2 : 1;
        wire done=(seen | good)==active && dut.received && finished && dut.post_count>=15;
        wire idle=watch && dut.next==(cfg ? CFG_IDLE : RC_IDLE);
        logic check=0;
        logic [2:0] best, fastest;
        always_ff @(posedge clk) begin
            tracking<=enter || stay;
            seen<=stay ? seen | good : 0;
            if (stay && good[low]) saved<=rates;
            check<=enter || stay || idle;
            best<=idle && done ? offer : dut.best_gen;
            fastest<=idle && done && offer>dut.fastest_seen ? offer : dut.fastest_seen;
        end

        // A qualified EP window may already be present at state entry.
        if (!rp) begin : entry
            logic carried=0;
            logic [79:0] previous;
            always_ff @(posedge clk) begin
                carried<=state==CFG_LANE_ACCEPT && dut.next==CFG_COMPLETE && numbered[0] && run[3:0]==8;
                previous<=last_ts[79:0];
            end
            always_comb cover(carried && cfg && good[0] && !seen && previous==last_ts[79:0]);
        end
        wire legal=dut.best_gen>=1 && dut.best_gen<=dut.fastest_seen && dut.fastest_seen<=5;
        always_comb begin
            if (tracking) assert(window && |active);
            if (check) assert({dut.best_gen,dut.fastest_seen}=={best,fastest});
            if (enter) assert(dut.clear_runs==(dut.next==RC_CONFIG));
            if (watch) begin
                assert(seen==(dut.trained & active));
                if (seen[low]) assert(saved==dut.saved_rates);
                assert(done==dut.config_complete);
            end
            if (idle && done) begin
                assert(dut.idle_rates==latest);
                cover(legal && cfg && active==4'b0011 && seen==4'b0001 && good==4'b0010 &&
                      numbered[0] && run[3:0]==7 && saved[4] && !rates[4] && !last_ts[80+37]);
                cover(legal && !cfg && active==4'b1100 && seen==active && good[2] &&
                      !saved[4] && rates[4] && dut.fastest_seen<5);
            end
            if (idle && !done) begin
                assert(gen>=3 && dut.ticks>=(cfg ? 127000 : 3048000));
                cover(legal && cfg && dut.ticks==127000 && good[low] && offer>dut.fastest_seen);
                cover(legal && !cfg && dut.ticks==3048000 && !good && seen[low] && offer<dut.best_gen);
            end
        end
    end
endmodule
