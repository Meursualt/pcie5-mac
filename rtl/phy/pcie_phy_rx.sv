module pcie_phy_rx #(
    parameter int LANES=4, PIPE_WIDTH=32,
    parameter bit DETECT_RETIMERS=1
) (
    input  logic clk, rst_n,
    input  logic [5:0] state,
    input  logic [2:0] gen,
    input  logic disable_scramble, precode,
    input  logic check_pattern,
    output logic [LANES*8-1:0] pattern_status,
    input  logic [LANES*3-1:0] seed_index,
    input  logic [LANES-1:0] rx_valid, rx_data_valid, rx_start_block,
    input  logic [LANES*2-1:0] rx_header,
    input  logic [LANES*3-1:0] rx_status,
    input  logic [LANES*PIPE_WIDTH-1:0] rx_data,
    input  logic [LANES*PIPE_WIDTH/8-1:0] rx_k,
    input  logic [LANES-1:0] active,
    input  logic [4:0] link_width,
    input  logic [3:0] lane_base,
    input  logic reversed, clear_runs, capture_data, framing_error,
    output logic [LANES-1:0] os_valid, inverted, ts2, link_pad, lane_pad, parity_error, disable_pair,
    output logic [LANES*4-1:0] os_kind, os_tail, run,
    output logic [3:0] idles,
    output logic [LANES*80-1:0] last_ts,
    output logic [LANES*15-1:0] margin,
    output logic [LANES-1:0] margin_valid,
    output logic [LANES-1:0] lane_error, buffer_fault, mixed_data, block_align_control,
    output logic [LANES-1:0] first_parity_error, second_parity_error,
    output logic [LANES-1:0] loop_end, symbol_lock,
    output logic stream_valid, block_start, os_boundary, rx_error, stream_error, pm_rx_pending, legacy_tail_pending,
    output logic [LANES*PIPE_WIDTH-1:0] stream_data,
    output logic [LANES*PIPE_WIDTH/8-1:0] stream_k
);
    import pcie_pkg::*;
    localparam int B=PIPE_WIDTH/8;
    wire [LANES*PIPE_WIDTH-1:0] data, aligned_data;
    wire [LANES*B-1:0] keep, aligned, aligned_k;
    wire [LANES-1:0] bad, ordered, available, data_stream, bad_sync, report, cutting, partial, draining;
    logic [LANES-1:0] pending;
    wire deskew_error, marker;
    wire legacy=gen<3;
    wire recovery=state==RC_EXIT || (state>=RC_LOCK && state<=EQ3);
    // Retire errors in stream order so a leading lane cannot erase data.
    // A marker without a block start denotes an invalid Sync Header (4.2.2.3.3).
    assign os_boundary=marker && block_start;
    logic bad_order;
    always_ff @(posedge clk)
        bad_order<=rst_n && !legacy && marker && (!block_start || |stream_k);
    // An empty lane that has left the stream can no longer supply
    // the missing word. One lane's EIOS still suffices for directed idle.
    wire stranded=(legacy || state==L0 || state==PM_EXIT || state==PM_EIOS || state==PM_WAIT) &&
                  |(active & ~available & ~data_stream & ~partial);
    // Keep the deskew queue until its last data and EIOS marker retire.
    // The framer's registered verdict is then available to the LTSSM.
    // Use only registered state when extending capture through the
    // last TS1. The current error still participates in PM arbitration.
    assign legacy_tail_pending=legacy && |(active & pending);
    assign pm_rx_pending=legacy ? |(active & cutting) : !stranded && |(active & available);
    // The framer already reports a marker received without EDS.
    wire order_error=bad_order && !framing_error;
    wire lane_fault=|(bad & active) || order_error;
    wire [LANES-1:0] queue_full, collecting;
    // Clear all lanes after the fault retires. Only a new TS2 or SDS
    // may start a stream while Recovery is waiting for its peer.
    wire discard=lane_fault || framing_error;
    wire [LANES*7-1:0] relative_space;
    localparam int PIN_BITS=LANES==1 ? 1 : $clog2(LANES);
    wire [PIN_BITS-1:0] first_pin=PIN_BITS'(lane_base+(reversed ? link_width[3:0]-1'b1 : 4'b0));
    logic [LANES-1:0] data_seen, stopped;
    wire [3:0] train_head[LANES], reference_head[2];
    // Normally lane zero provides the first packet start after a SKP.
    // At x16 a DLLP may be followed by STP on lane eight in the same row.
    wire wide=LANES==16 && link_width==16;
    logic [63:0] markers[2];
    wire [6:0] reference_space[2];
    wire [1:0] reference_done, reference_valid;
    wire [PIN_BITS-1:0] companion=PIN_BITS'(reversed ? 7 : 8);
    for (genvar r=0;r<2;r++) begin : history
        wire [PIN_BITS-1:0] pin=r==0 ? first_pin : companion;
        wire [B-1:0] incoming=aligned[B*pin+:B];
        // Keep committed markers at their old positions. A queued
        // candidate follows this beat's data and its own prefix.
        wire [2:0] lead=3'($countones(incoming))+3'(train_head[pin][1:0]);
        wire [3:0] kind=os_kind[4*pin+:4];
        wire in_set=collecting[pin] || (os_valid[pin] && (kind==OS_TS1 || kind==OS_TS2));
        assign reference_head[r]=in_set ? 4'b1000 : {train_head[pin][3],lead};
        assign reference_space[r]=relative_space[7*pin+:7]+7'(B);
        assign reference_done[r]=stopped[pin];
        // After local lock loss only an active reference stream can
        // still supply a marker for the pending data.
        assign reference_valid[r]=data_stream[pin] &&
                                  (rx_valid[pin] || (symbol_lock[pin] && !train_head[pin][2]));
        logic [63:0] next_marks;
        always @* begin
            next_marks=markers[r];
            for (int j=0;j<B;j++) if (incoming[j])
                next_marks={aligned_k[B*pin+j] && (aligned_data[PIPE_WIDTH*pin+8*j+:8]==STP ||
                            (r==0 && aligned_data[PIPE_WIDTH*pin+8*j+:8]==SDP)),next_marks[63:1]};
        end
        always_ff @(posedge clk)
            if (!rst_n || !legacy || !capture_data || deskew_error || discard) markers[r]<=0;
            else markers[r]<=next_marks;
    end
    for (genvar i=0;i<LANES;i++) begin : lane
        // PIPE 5.1 9.4. RxElecIdle can lead the buffered EIOS. Drain
        // through that set, then discard the tail until symbol lock drops.
        wire [3:0] kind=os_kind[4*i+:4], tail=os_tail[4*i+:4];
        wire eios=os_valid[i] && (kind==OS_EIOS || tail==OS_EIOS);
        wire drained;
        wire locked, valid, extended;
        // A lost queue segment invalidates both the parser and LFSR.
        logic resync;
        always_ff @(posedge clk)
            if (!rst_n || !legacy || !rx_valid[i] || !capture_data || state==RC_LOCK) resync<=0;
            else if (queue_full[i]) resync<=1;
        assign symbol_lock[i]=locked;
        wire [PIPE_WIDTH-1:0] raw;
        wire [B-1:0] keys, removed;
        wire [2:0] status;
        wire peer_start=wide && i==first_pin;
        wire [6:0] free_after=relative_space[7*i+:7]+7'(B)-7'($countones(aligned[B*i+:B]));
        pcie_skp_resolve #(.W(PIPE_WIDTH)) compensation(
            .clk,.rst_n,.legacy,.rx_valid(&{rx_valid[i],!resync,!queue_full[i]}),
            .rx_data_valid(rx_data_valid[i]),
            .rx_data(rx_data[i*PIPE_WIDTH+:PIPE_WIDTH]),.rx_k(rx_k[B*i+:B]),.rx_status(rx_status[3*i+:3]),
            .lane_zero(i==first_pin),.train_head(train_head[i]),
            .before_data(!data_seen[i] && (state==CFG_COMPLETE || state==RC_CONFIG)),
            .compare_lane(active[i] && (i!=first_pin || wide) && data_seen[i] && capture_data),
            .reference_valid(reference_valid[peer_start]),
            .reference_head(reference_head[peer_start]),
            .space(free_after),.reference_space(reference_space[peer_start]),
            .reference_done(reference_done[peer_start]),.markers(markers[peer_start]),
            .overflow(queue_full[i]),
            .locked,.valid,.raw,.keys,.status,.shortened(removed),.extended);
        // PIPE 5.1 8.14. A final four-symbol removal exposes the
        // tail at block start. E1 without that indication starts SDS.
        wire [7:0] id=raw[7:0];
        wire [1:0] sync=rx_header[2*i+:2];
        wire bare=!legacy && rx_start_block[i] && sync==HDR_OS && status==3'b010 &&
                  (id==SKP_END || (gen>=4 && id==SKP_CTL));
        wire [B-1:0] shortened=legacy ? removed : B'(bare);
        wire idle=!locked || drained;
        wire step=valid && !drained;
        wire [79:0] ts;
        wire [3:0] skp_check;
        wire parity_fault;
        wire [1:0] retimer_error;
        wire normal=active[i] && state!=POLL_COMPLIANCE && state!=LB_ACTIVE;
        assign parity_error[i]=parity_fault && normal;
        assign first_parity_error[i]=retimer_error[0] && normal;
        assign second_parity_error[i]=retimer_error[1] && normal;
        wire pl,pn;
        pcie_lane_codec #(.PIPE_WIDTH(PIPE_WIDTH),.RX(1)) codec(
            .clear_parity(state==RC_SPEED || state==DET_QUIET),.skp_check,.shortened,
            .clk, .rst_n, .idle, .step, .gen, .seed_index(seed_index[3*i+:3]),
            .disable_scramble, .precode, .start_block(rx_start_block[i]),
            .header(rx_header[2*i+:2]), .data_k(keys),
            .controls({keys,raw}),
            .data_in(raw), .data_out(data[i*PIPE_WIDTH+:PIPE_WIDTH]),
            .lfsr(), .parity(), .parity_error(parity_fault),.retimer_error);
        wire raw_valid, truncated;
        logic aligned_ts;
        // Base 5.0 4.2.2.2.1. Each receiver has to see a valid EIEOS
        // before TS traffic can qualify in Recovery. An EIEOS that
        // brought the port out of L0 also establishes this alignment.
        wire block_starting=!legacy && rx_valid[i] && rx_data_valid[i] && rx_start_block[i];
        wire undefined_header=block_starting && sync!=HDR_DATA && sync!=HDR_OS;
        always_ff @(posedge clk) begin
            if (!rst_n || idle || legacy || undefined_header || state==RC_WAIT ||
                (!recovery && state!=L0)) aligned_ts<=0;
            else if (raw_valid && kind==OS_EIEOS) aligned_ts<=1;
            else if (state==L0 || (raw_valid && kind==OS_SDS)) aligned_ts<=0;
        end
        assign os_valid[i]=raw_valid && (legacy || aligned_ts ||
                           (kind!=OS_TS1 && kind!=OS_TS2) || !recovery);
        // PIPE 8.15.1 and 9.4. Only a located decode error entirely
        // beyond the four-symbol Gen1 EIOS belongs to the discarded tail.
        wire [B-1:0] edb, marked, past_eios;
        wire drain;
        // When a peer is cutting the stream, a lane already closed by
        // EIOS or TS1 must also release its last partial word.
        wire finish=drain || (legacy && !data_stream[i] && |(draining & active));
        wire located=status[1:0]==0 && |edb;
        wire tail_only=located && !(|(edb & ~past_eios));
        // If the fourth symbol crosses a word boundary it can still
        // carry a fault, even after several cycles without valid data.
        wire reported=&{valid,!past_eios[0],status[2]};
        wire decode_error=reported && !tail_only;
        pcie_os_rx #(.PIPE_WIDTH(PIPE_WIDTH)) parser(
            .clk,.rst_n,.idle(!locked),.step(valid),.drained,.past_eios,.collecting(collecting[i]),
            .symbol_error(status[2]),.shortened,.extended(legacy ? extended : status==3'b001),.gen,.start_block(rx_start_block[i]),
            .header(rx_header[2*i+:2]), .data_in(data[i*PIPE_WIDTH+:PIPE_WIDTH]),
            .raw,.data_k(keys),.keep(keep[B*i+:B]),.os_valid(raw_valid),.truncated,
            .os_kind(os_kind[4*i+:4]), .os_tail(os_tail[4*i+:4]),
            .ts, .pad_link(pl), .pad_lane(pn), .inverted(inverted[i]),
            .margin(margin[15*i+:15]), .margin_valid(margin_valid[i]),.skp_check);
        // The loopback detector needs the fourth symbol even when the
        // ordinary EIOS parser already recognized COM and two IDLs.
        pcie_loop_exit #(.PIPE_WIDTH(PIPE_WIDTH)) loop_monitor(
            .clk,.rst_n,.enable(state==LB_ACTIVE && active[i] && rx_valid[i]),.step(rx_data_valid[i]),.gen,
            .start_block(rx_start_block[i]),.header(rx_header[2*i+:2]),
            .data(rx_data[i*PIPE_WIDTH+:PIPE_WIDTH]),.data_k(legacy ? rx_k[B*i+:B] : B'(0)),.done(loop_end[i]));
        pcie_pattern_check #(.PIPE_WIDTH(PIPE_WIDTH)) monitor(
            .clk,.rst_n,.enable(check_pattern),.legacy,.step,.aligned(locked),
            .receive_error(decode_error),.raw,
            .decoded(data[i*PIPE_WIDTH+:PIPE_WIDTH]),.data_k(keys),.keep(keep[B*i+:B]),
            .status(pattern_status[8*i+:8]));
        assign bad_sync[i]=data_stream[i] && undefined_header && !truncated;
        wire invalid_order=capture_data && ordered[i] && sync==HDR_OS &&
                           !bare && id!=skp_id(gen) && id!=EIEOS && id!=EIOS;
        // Gen3+ has no K codes. Carry the fault on the queued marker.
        // A leading lane may finish decoding this same set as OS_BAD
        // before the other lanes reach its marker, or after it retires.
        logic rejected, header_report;
        always_ff @(posedge clk)
            header_report<=rst_n && capture_data && bad_sync[i];
        always_ff @(posedge clk)
            if (!rst_n || idle || !capture_data || legacy) rejected<=0;
            else if (invalid_order || raw_valid) rejected<=invalid_order;
        wire config_decode=legacy && state>=CFG_WIDTH_START && state<=CFG_IDLE && reported;
        // Initial lock may expose an incomplete training set. Check
        // framing while processing a stream or after arrival in L0.
        wire checking=capture_data && (data_stream[i] || state==L0);
        // Only RxStatus 100 can describe the queued Sync Header itself.
        // Buffer overflow and underflow still require immediate recovery.
        wire pipe_fault=reported && (!(bad_sync[i] || truncated) || |status[1:0]);
        // PIPE 5.1 8.15.1-2. An EDB substitution can locate a decode
        // error. Disparity can affect any symbol of this lane's word.
        wire mark_word=&{legacy,data_stream[i],capture_data,reported,status[1:0]==0 || status[1:0]==3};
        wire code_fault=mark_word && !tail_only;
        assign marked=legacy && finish ? '1 : mark_word ? (located ? edb : '1) : '0;
        for (genvar j=0;j<B;j++) begin : symbol
            localparam int K=B*i+j;
            assign edb[j]=keys[j] && raw[8*j+:8]==EDB;
            // K00 is illegal on the wire. Mark only after descrambling
            // and OS extraction, so the framer sees the error in order.
            assign aligned_data[8*K+:8]=marked[j] ? RX_ERROR_K : data[8*K+:8];
        end
        assign aligned_k[B*i+:B]=legacy ? keys | marked : B'(invalid_order);
        // If the parser removed the first faulty symbol, retain only
        // data before it. An END following that EDB cannot close a TLP.
        wire [B-1:0] payload=keep[B*i+:B];
        wire [B-1:0] first_fault=located ? edb & -edb : '1;
        wire ordered_fault=~|{!code_fault,first_fault & payload};
        wire [B-1:0] prefix=payload & (first_fault-1'b1);
        wire immediate=|{queue_full[i],!tail_only && config_decode,&{!tail_only,checking,pipe_fault,!mark_word}};
        // A slower lane can finish the same set after Recovery begins.
        logic started, in_set;
        wire bad_set=os_valid[i] && !rejected && !header_report &&
                     (kind==OS_BAD || tail==OS_BAD);
        // Once discarded, a late result from the same set is lane-only.
        // Use the old stream state even when an EIOS shares this beat.
        wire malformed=bad_set && (in_set ? capture_data && started : checking);
        // PIPE 5.1 8.15.3. Report 101/110 on the affected data beat.
        wire buffer_error=reported && ^status[1:0];
        assign buffer_fault[i]=state==L0 && active[i] && buffer_error;
        wire late_buffer=in_set && !rx_start_block[i] && buffer_error;
        // A malformed SKP can be recognized after its marker was queued.
        // Stop this lane at the fault and retire its older words first.
        logic notified;
        assign drain=capture_data && (malformed || pending[i]);
        // Complete a partial 8b/10b word with the in-band error code.
        // The framer can accept END before it or reject an interrupted TLP.
        wire [6:0] gap=relative_space[7*i+:7] & 7'(B-1);
        wire [B-1:0] fill=legacy ? B'((1<<gap)-1) : '0;
        assign partial[i]=|fill;
        assign draining[i]=drain;
        assign cutting[i]=ordered_fault || drain;
        // With no residual data, report immediately and cut the framer
        // only after the queued words retire. Otherwise K00 or a stranded
        // lane reports the fault at its position in the stream.
        wire early=~|{!ordered_fault,drain,prefix,fill};
        wire hold=rst_n && capture_data && active[i] && !deskew_error && !discard;
        always_ff @(posedge clk) begin
            pending[i]<=hold && (drain || ordered_fault);
            notified<=hold && (early || notified);
        end
        always_ff @(posedge clk)
            if (!rst_n || idle || legacy) in_set<=0;
            else if (block_starting && !truncated)
                in_set<=ordered[i] && active[i] && capture_data && !drain && !discard && !deskew_error;
            else if (raw_valid) in_set<=0;
        wire cut=drain && ((!available[i] && !(|fill)) || stranded) && !framing_error;
        assign bad[i]=immediate || cut;
        assign report[i]=|{immediate,early,cut && !notified};
        // A four-symbol Control SKP may follow a truncated block on this beat.
        assign lane_error[i]=active[i] && (immediate || (bad_set && (checking || in_set) && !(legacy && pending[i])) ||
            late_buffer || code_fault || invalid_order || header_report ||
            (os_valid[i] && (kind==OS_CTL || tail==OS_CTL) && !margin_valid[i]));
        // Match PIPE errors to the parser's registered event. A fault
        // on the next word must not hide a preceding good TS. A trailing
        // EIOS also breaks the run after that TS has become visible.
        logic break_run;
        always_ff @(posedge clk)
            break_run<=rst_n && (decode_error || (os_valid[i] && (tail==OS_EIOS || tail==OS_BAD)));
        pcie_ts_watch #(.PIPE_WIDTH(PIPE_WIDTH)) watch(
            .clk,.rst_n,.clear(|{clear_runs,!locked,break_run}),.legacy,.state,
            .os_valid(os_valid[i]), .inverted(inverted[i]), .pad_link(pl), .pad_lane(pn),
            .os_kind(os_kind[4*i+:4]), .ts, .keep(keep[B*i+:B]), .run(run[4*i+:4]),
            .check_retimers(DETECT_RETIMERS && gen==1), .disable_pair(disable_pair[i]),
            .ts2(ts2[i]), .link_pad(link_pad[i]), .lane_pad(lane_pad[i]), .last(last_ts[80*i+:80]));
        // The first data following TS2 or SDS defines symbol time zero
        // independently on each physical lane, before removing lane skew.
        wire start=os_valid[i] && (legacy ? kind==OS_TS2 :
                   kind==OS_SDS && (!recovery || aligned_ts));
        wire closing=eios || (os_valid[i] && (kind==OS_TS1 || kind==OS_EIEOS));
        always_ff @(posedge clk or negedge rst_n)
            if (!rst_n) started<=0;
            else if (!capture_data || idle || deskew_error || closing || discard) started<=0;
            else if (start) started<=1;
        // Compare positions only after the first data of this stream.
        // Lane zero can finish a true training set ahead of its peers.
        always_ff @(posedge clk) begin
            if (!rst_n || !capture_data || !legacy || deskew_error) begin
                data_seen[i]<=0; stopped[i]<=0;
            end else if (closing || bad_set || (start && data_seen[i]) || !locked) begin
                data_seen[i]<=0; stopped[i]<=stopped[i] || data_seen[i];
            end else if (data_stream[i] && |keep[B*i+:B]) begin
                data_seen[i]<=1; stopped[i]<=0;
            end
        end
        // Queue one marker at the first beat of an ordered set. It
        // reaches the framer after every preceding data beat on every lane.
        assign data_stream[i]=(started || start) && !closing;
        assign ordered[i]=block_starting && data_stream[i] &&
                          sync!=HDR_DATA && !truncated;
        assign aligned[B*i+:B]=finish ? fill : ordered_fault ? prefix :
                              ordered[i] ? '1 : payload & {B{data_stream[i]}};
    end
    // Base 5.0 4.2.6.3.6 and 4.2.6.4.5. Qualify eight common Idle
    // Symbol Times. Only deskewed Data Stream symbols can contribute.
    wire [B-1:0] idle_symbols;
    logic [3:0] idle_next;
    always @* begin
        idle_next=idles;
        for (int j=0;j<B;j++)
            if (!idle_next[3]) idle_next=idle_symbols[j] ? idle_next+1'b1 : 0;
    end
    always_ff @(posedge clk)
        if (|{!rst_n,!capture_data,clear_runs,rx_error,framing_error,active & ~data_stream}) idles<=0;
        else if (stream_valid) idles<=idle_next;

    pcie_deskew #(.LANES(LANES),.PIPE_WIDTH(PIPE_WIDTH)) deskew(
        .clk,.rst_n,.clear(!capture_data || discard),.active, .start_block(rx_start_block & {LANES{!legacy}} & ~bad_sync),
        .link_width,.lane_base,.reversed,.data_in(aligned_data),.data_k(aligned_k),
        .keep(aligned),.ordered,.os_boundary(marker),.idle_symbols,
        .valid(stream_valid),.block_start,.error(deskew_error),.mixed_data,.available,.relative_space,
        .data_out(stream_data),.k_out(stream_k));
    assign block_align_control={LANES{!legacy && state!=LB_ACTIVE && !(|(data_stream & active))}};
    // A removed SKP can precede retirement of an earlier END on another lane.
    // Report it without invalidating the queued TLP (Base 5.0 3.6.3.1).
    assign stream_error=deskew_error || lane_fault;
    assign rx_error=|{deskew_error,order_error,report & active};
endmodule
