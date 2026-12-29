// One lane of Recovery.Equalization. The full-swing profile defaults
// to FS=40, LF=12, P4. A configurable PHY can supply its own table.
module pcie_equalizer #(
    parameter bit ROOT_PORT=0,
    parameter bit REQUEST_PRECODE=0, DYNAMIC_PRESETS=0,
    parameter int ROUND_TRIP_NS=500,
    parameter logic [2:0] GEN3_RX_HINT=0
) (
    input  logic clk, rst_n, active,
    input  logic [5:0] state,
    input  logic [2:0] gen, proposed_gen, preset_gen,
    input  logic [4:0] pclk_rate,
    input  logic tx_precode, select_deemphasis,
    input  logic [3:0] test_preset,
    input  logic [197:0] preset_taps,
    input  logic [11:0] local_limits,
    output logic [14:0] trained_presets,
    input  logic [79:0] ts,
    input  logic ts2, tx_ts1, rx_ts1,
    input  logic [3:0] run,
    input  logic eval_done, eval_good, taps_ready,
    output logic eval_req, eval_reject, accepted, setting_error,
    input  logic request_eq, preset_exchange, restore_eq, restart_eq,
    output logic [17:0] deemph,
    output logic [11:0] peer_limits,
    output logic [30:0] eq
);
    import pcie_pkg::*;
    if (ROOT_PORT && GEN3_RX_HINT==7) initial $fatal(1,"Reserved Gen3 Rx preset hint");
    wire [5:0] FS=DYNAMIC_PRESETS ? local_limits[5:0] : 6'd40;
    wire [5:0] LF=DYNAMIC_PRESETS ? local_limits[11:6] : 6'd12;
    function automatic logic [17:0] fixed_taps(input logic [3:0] preset);
        logic [5:0] pre, post;
        pre=0; post=0;
        case (preset)
            0: post=10;
            1: post=7;
            2: post=8;
            3: post=5;
            5: pre=4;
            6: pre=5;
            7: begin pre=4; post=8; end
            8: begin pre=5; post=5; end
            9: pre=7;
            10: post=14;
            default: ;
        endcase
        return {post,6'd40-pre-post,pre};
    endfunction
    wire [17:0] coeff[0:15];
    for (genvar p=0;p<16;p++) begin : map
        localparam int INDEX=p<=10 ? p : 4;
        assign coeff[p]=DYNAMIC_PRESETS ? preset_taps[18*INDEX+:18] : fixed_taps(4'(INDEX));
    end
    wire [1:0] phase=state==EQ1 ? 1 : state==EQ2 ? 2 : state==EQ3 ? 3 : 0;
    wire requester=active && (ROOT_PORT ? state==EQ3 : state==EQ2);
    wire responder=active && (ROOT_PORT ? state==EQ2 : state==EQ3);
    wire match_phase=run>=2 && !ts2 && ts[49:48]==phase;
    wire [3:0] requested=ts[54:51];
    wire [5:0] pre=ts[61:56], main=ts[69:64], post=ts[77:72];
    wire legal=pre<=FS/4 && 8'(pre)+8'(main)+8'(post)==8'(FS) && 8'(main)>=8'(pre)+8'(post)+8'(LF);
    wire supported=ts[55] ? requested<=10 : legal;
    wire [7:0] hint=gen<3 ? ts[55:48] : ts[63:56];
    logic [3:0] preset, initial_preset, candidate, last_valid;
    logic retry_last;
    wire [3:0] trial=retry_last ? last_valid : candidate;
    logic [17:0] setting;
    // PIPE 5.1 sections 7.1.16-17. A rate return can skip Phase 1.
    logic [2:0][11:0] remote_limits;
    assign peer_limits=gen>=3 ? remote_limits[gen-3] : 0;
    logic [21:0] saved[0:2];
    logic [3:0] start_preset[0:2];
    // With no new EQ TS2, choose a supported starting preset (Base 5.0 p353).
    wire [3:0] prior=start_preset[gen-3];
    wire [3:0] redo_preset=!ROOT_PORT && restore_eq && prior>10 ? 4'd4 : prior;
    logic was_equalizing;
    logic reject, loop_deemphasis;
    logic [3:0] reply_preset;
    logic [22:0] sent_reply;
    logic [17:0] rejected;
    logic compare_preset;
    logic [3:0] accepted_preset;
    assign setting_error=!ROOT_PORT && compare_preset && state==RC_LOCK &&
                         !ts2 && run>=8 && ts[49:48]==0 && requested!=accepted_preset;
    logic [22:0] age;
    // Base 5.0 4.2.6.4.2. Time the request from its first transmitted
    // TS1. Wait for 500 ns plus the round trip, and hold for at least 1 us.
    localparam int HOLD_NS=ROUND_TRIP_NS>500 ? 500+ROUND_TRIP_NS : 1000;
    if (ROUND_TRIP_NS<0 || ROUND_TRIP_NS>99000)
        initial $fatal(1,"Round trip must be between 0 and 99000 ns");
    // As in the LTSSM, use a 1.016 factor for the shortest PCLK.
    // rx_ts1 marks the end. Allow one full Gen3 PIPE block (16 ns)
    // so that both TS1s start after settling. Reserve at least 32
    // more ticks for the pair and score in the nominal 100 us slot.
    localparam int SETTLE=(HOLD_NS*635+9999)/10000+1;
    localparam int RETRY=SETTLE+32>6250 ? SETTLE+32 : 6250;
    wire [22:0] settle_cycles=23'(SETTLE)<<pclk_rate;
    wire [22:0] retry_cycles=23'(RETRY)<<pclk_rate;
    logic reply, seen, scored, pending_advance;
    wire echoed=reply && seen && match_phase && requested==trial;
    // A second rejection can be registered on the PHY score edge.
    // Mask it before the LTSSM can retire this preset (4.2.6.4.2).
    assign eval_reject=requester && echoed && ts[78];
    assign accepted=scored && !eval_reject;
    // Keep the trial through the watcher's register on a failed score or timeout.
    wire failed=age>=retry_cycles || (eval_req && eval_done && !eval_good);
    wire advance=eval_reject || pending_advance || (failed && !rx_ts1);

    wire testing=state==POLL_COMPLIANCE || state==POLL_CHANGE || state==POLL_DRAIN;
    wire loop_setting=state==LB_CHANGE || state==LB_ENTRY || state==LB_ACTIVE;
    // Only the lane under test participates in loopback equalization.
    // Other lanes drive the P4 noise profile (Base 5.0 4.2.6.4.2).
    assign deemph=gen>=3 ? (testing ? coeff[test_preset] : active ? setting : coeff[4]) :
                  gen==2 ? 18'(testing ? test_preset[0] :
                      loop_setting ? loop_deemphasis : select_deemphasis) : 18'd1;
    always @* begin
        eq=0;
        if (state==RC_CONFIG && preset_exchange) begin
            if (gen<3 && proposed_gen==3 && ROOT_PORT) eq[7:0]={1'b1,4'd4,GEN3_RX_HINT};
            if (gen<3 && proposed_gen==5) eq[7:0]={1'b1,4'd4,2'b0,REQUEST_PRECODE};
            if ((gen==3 && proposed_gen==4) || (gen==4 && proposed_gen==5))
                eq[15:8]={1'b1,4'd4,2'b0,REQUEST_PRECODE && proposed_gen==5};
        end else if (gen>=3 && (state==RC_LOCK || (state>=EQ0 && state<=EQ3))) begin
            eq[1:0]=phase;
            // Keep a continuous scrambled sequence during receiver evaluation.
            eq[2]=requester && !accepted;
            eq[6:3]=requester ? trial : responder ? reply_preset : preset;
            eq[7]=requester;
            eq[13:8]=state==EQ1 ? FS : setting[5:0];
            eq[14]=gen==5 && tx_precode;
            eq[21:16]=state==EQ1 ? LF : setting[11:6];
            eq[29:24]=setting[17:12];
            // Preserve the received identifier with P4 coefficients when
            // Phase 0 follows a reserved starting preset (Base 5.0 p353).
            if (!ROOT_PORT && state==EQ0 && preset>10) eq[30]=1;
            // Base 5.0 §4.2.3. Advertise a changed setting only after
            // PHY setup. Keep the complete previous reply while waiting.
            if (responder && !taps_ready)
                {eq[30],eq[6:3],eq[29:24],eq[21:16],eq[13:8]}=sent_reply;
            else if (responder && reject) begin
                eq[30]=1;
                {eq[29:24],eq[21:16],eq[13:8]}=rejected;
            end
        end
        if (state==RC_LOCK && ROOT_PORT && preset_exchange) begin
            if (gen<3) eq[7:0]={1'b1,4'd4,proposed_gen==3 ? GEN3_RX_HINT : {2'b0,REQUEST_PRECODE}};
            else eq[7]=1;
        end
        // The request rate uses the non-sequential encoding of Table 4-7.
        if (state==RC_CONFIG && gen>=3 && request_eq) begin
            eq[7]=1;
            eq[5:4]=gen==3 ? 0 : gen==4 ? 2 : 1;
        end
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            preset<=4; initial_preset<=4; setting<=fixed_taps(4);
            candidate<=4; last_valid<=15; retry_last<=0;
            loop_deemphasis<=0; compare_preset<=0; accepted_preset<=0; was_equalizing<=0;
            trained_presets<={ROOT_PORT ? GEN3_RX_HINT : 3'b111,12'hfff};
            reply<=0; seen<=0; pending_advance<=0;
            reply_preset<=4; sent_reply<={1'b0,4'd4,fixed_taps(4)};
            eval_req<=0; scored<=0; age<=0; reject<=0; rejected<=0; remote_limits<=0;
        end else begin
            was_equalizing<=state>=EQ0 && state<=EQ3;
            if (state==RC_LOCK && was_equalizing && gen>=3)
                saved[gen-3]<={preset,setting};
            // Keep the starting preset separate from the final, tuned FIR.
            if (state==EQ1) start_preset[gen-3]<=preset;
            if (restart_eq) begin
                preset<=redo_preset;
                setting<=coeff[redo_preset];
            end
            if (state==DET_QUIET) begin
                remote_limits<=0;
                // Restore EP capture defaults after DL_Down (2.9.1).
                if (!ROOT_PORT) trained_presets<='1;
                initial_preset<=4; preset<=4; setting<=fixed_taps(4);
            end
            if (state==DET_QUIET || state==RC_CONFIG || state==RC_SPEED || state==EQ0)
                compare_preset<=0;
            if (state==RC_IDLE) loop_deemphasis<=select_deemphasis;
            if (state==CFG_WIDTH_START && !ts2 && run>=2 && ts[42]) begin
                loop_deemphasis<=ts[38];
                if (ts[55]) begin
                    preset<=requested; setting<=coeff[requested];
                end
            end
            // The PHY supplies target-rate taps during the idle interval.
            if (state==LB_CHANGE) setting<=coeff[preset];
            if (state==LB_ENTRY && gen>=3 && !ts2 && run>=2 &&
                ts[49:48]==(ROOT_PORT ? 2 : 3) && supported)
                setting<=ts[55] ? coeff[requested] : {post,main,pre};
            if (state==RC_LOCK) initial_preset<=4;
            if (state==RC_CONFIG && preset_gen>=3 && (!ROOT_PORT || preset_gen>3)) begin
                // Reserved EQ TS2 presets fall back to the RP's local P4 (4.2.6.4.2.1.1).
                initial_preset<=ROOT_PORT && hint[6:3]>10 ? 4'd4 : hint[6:3];
                trained_presets[4*(preset_gen-3)+:4]<=hint[6:3];
                if (gen<3 && preset_gen==3) trained_presets[14:12]<=hint[2:0];
            end
            if (state==RC_SPEED) begin
                if (restore_eq) {preset,setting}<=saved[gen-3];
                else begin
                    preset<=initial_preset;
                    setting<=coeff[initial_preset];
                end
            end
            if ((state==EQ0 || state==EQ1) && !ts2 && run>=2 && ts[49:48]==1)
                remote_limits[gen-3]<={ts[69:64],ts[61:56]};
            // Base 5.0 4.2.3. A coefficient reply repeats the last preset
            // sent, including a TS1 launched on this edge. An EIEOS can
            // leave a preset response pending. RcvrLock uses the applied one.
            if (!responder) sent_reply<={1'b0,preset,setting};
            else if (tx_ts1) sent_reply<={eq[30],eq[6:3],eq[29:24],eq[21:16],eq[13:8]};
            if (!responder) begin
                reject<=0;
                reply_preset<=preset;
            end else if (match_phase) begin
                if (ts[55]) reply_preset<=requested;
                else reply_preset<=tx_ts1 ? eq[6:3] : sent_reply[21:18];
                reject<=!supported;
                if (!supported)
                    rejected<=ts[55] ? setting : {post,main,pre};
                else begin
                    if (ts[55]) preset<=requested;
                    setting<=ts[55] ? coeff[requested] : {post,main,pre};
                end
            end
            // The TS watcher registers ts and run on the rx_ts1 edge.
            // Require two arrivals after settling, ignoring a retained run.
            reply<=requester && !advance && rx_ts1 && age>=settle_cycles;
            pending_advance<=requester && failed && !advance;
            if (!requester) begin
                candidate<=4; last_valid<=15; retry_last<=0;
                age<=0; scored<=0; eval_req<=0; seen<=0;
            end else if (!accepted) begin
                if (tx_ts1 || age!=0) age<=age+1'b1;
                if (reply) seen<=1;
                if (echoed && !ts[78] && !eval_done) eval_req<=1;
                if (advance) begin
                    // PIPE 5.1 section 7.1.7. After a NACK, rescore the
                    // last accepted setting once before continuing the sweep.
                    if (!eval_reject && eval_req) last_valid<=trial;
                    if (!retry_last) candidate<=candidate==10 ? 0 : candidate+1'b1;
                    retry_last<=eval_reject && last_valid!=15 && last_valid!=trial;
                    age<=0; scored<=0; eval_req<=0; seen<=0;
                end else if (eval_req && eval_done && !failed) begin
                    scored<=1; eval_req<=0;
                    if (!ROOT_PORT) begin compare_preset<=1; accepted_preset<=trial; end
                end
            end
        end
    end
endmodule
