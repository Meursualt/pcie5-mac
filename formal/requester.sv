// The requester must always have space for the worst legal split.
// Availability of a Tag alone is insufficient when the client stalls.
module proof_requester #(
    parameter bit ROOT_PORT=0, DATA=0,
    parameter int TAGS=8, MAX_PAYLOAD=128
) (
    input logic clk, rst_n, tick_us, cpl_tick_us, dl_active, dl_up, timeout_disable, rcb_128,
    input logic [15:0] bdf, req_target, req_cookie,
    input logic bus_master, memory_enable, io_enable, isa_enable, d3hot,
    input logic [2:0] mps, mrrs, req_op,
    input logic [7:0] secondary_bus, subordinate_bus,
    input logic [31:0] io_base, io_limit, mem_window, pref_window, pref_upper_base, pref_upper_limit,
    input logic req_valid, rsp_ready, cpl_valid,
    input logic [1:0] tx_ready,
    input logic [63:0] req_addr,
    input logic [10:0] req_len, cpl_len,
    input logic [6:0] rx_cpl_level,
    input logic [3:0] rx_cpl_prior,
    input logic rx_post_pop,
    input logic [5:0] watch_slot,
    input logic [$clog2(TAGS)-1:0] watch_tag,
    input logic [3:0] req_first_be, req_last_be,
    input logic cpl_oversize,
    input logic [95+(DATA ? MAX_PAYLOAD*8 : 0):0] cpl
);
    import pcie_tlp_pkg::*;
    localparam int T=MAX_PAYLOAD*8+160;
    wire req_ready, req_error, rsp_valid, transactions_pending, wire_pending;
    wire [1:0] tx_valid;
    pcie_requester #(.ROOT_PORT(ROOT_PORT),.MAX_PAYLOAD(MAX_PAYLOAD),.TAGS(TAGS),.CPL_DEPTH(64)) dut(
        .*,.cpl(T'(cpl)),.req_data('0),.rsp_cookie(),.rsp_status(),.rsp_len(),
        .rsp_byte_count(),.rsp_lower(),.rsp_last(),.rsp_poisoned(),.rsp_data(),
        .tx_tlp(),.tx_len(),.cpl_ready(),.unexpected_cpl(),
        .malformed_cpl(),.cpl_timeout());

    // Check the complete FIFO input. Use the payload as received
    // and the three response sources independently of the DW mask.
    if (DATA) begin : words_check
        localparam int W=MAX_PAYLOAD*8;
        localparam logic [W-1:0] ONES=W'(32'hffffffff);
        wire [W-1:0] from_wire=cpl[96+:W] & ({W{1'b1}}>>(W-32*dut.count));
        wire [W+51:0] local_result={req_cookie,UR,11'b0,dut.request_bytes,dut.request_lower,
                                   1'b1,1'b0,req_op==CFG_RD ? ONES : W'(0)};
        wire [W+51:0] aborted={dut.cookie[dut.timeout_id],dut.deadline ? TIMEOUT : UR,11'b0,
                              dut.bytes_left[dut.timeout_id],dut.lower[dut.timeout_id],1'b1,1'b0,
                              !dut.deadline && dut.op[dut.timeout_id]==CFG_RD ? ONES : W'(0)};
        wire [W+51:0] completed={dut.cookie[dut.id],dut.status,dut.count,dut.bytes_left[dut.id],
                                dut.lo,dut.final_part,dut.has_data && cpl[22],
                                dut.op[dut.id]==CFG_RD && dut.status!=SC ? ONES : from_wire};
        wire [W+51:0] expected=dut.local_ur ? local_result : dut.expire ? aborted : completed;
        (* keep *) wire same_word=!dut.enqueue || {dut.response_meta,dut.response_data}==expected;
    end

    // A priority scan is the reference for the three parallel selectors.
    localparam int A=$clog2(TAGS);
    function automatic logic [A-1:0] lowest(input logic [TAGS-1:0] mask);
        lowest=0;
        for (int i=TAGS-1;i>=0;i--) if (mask[i]) lowest=A'(i);
    endfunction

    // Count touched RCB regions directly from the first and last DW.
    wire [2:0] shift=ROOT_PORT || rcb_128 ? 3'd7 : 3'd6;
    wire [12:0] last_byte={1'b0,req_addr[11:0]}+{req_len,2'b00}-1'b1;
    wire [6:0] blocks=7'((last_byte>>shift)-(req_addr[11:0]>>shift)+1);
    wire [7:0] occupancy={1'b0,dut.queued}+{1'b0,dut.reserved};
    wire consume=rsp_ready && rsp_valid;
    wire absent=ROOT_PORT && (req_op==CFG_RD || req_op==CFG_WR) &&
                req_target[15:8]==secondary_bus && |req_target[7:3];
    wire issue=req_valid && req_ready && !req_error && req_op!=MWR && dl_up && !absent && !d3hot;
    // Check every successful read fragment against the saved RCB.
    // The large datapath gets the oversize decision with the queued packet.
    wire [A-1:0] id=cpl[80+:A];
    wire [9:0] encoded={cpl[17:16],cpl[31:24]};
    wire [10:0] length={encoded==0,encoded};
    wire read_part=cpl_valid && dut.cpl_ready && dut.matched && dut.op[id]==MRD &&
        cpl[7:0]==CPLD && cpl[14:12]==0 && cpl[21:20]==0 && cpl[55:53]==0 && mps<=5;
    wire last=length==dut.words[id];
    wire too_large=MAX_PAYLOAD==128 ? length>(11'd32<<mps) : cpl_oversize;
    wire wrong_size=cpl_len!=length+(cpl[23] ? 4 : 3) || too_large;
    wire [11:0] raw_count={cpl[51:48],cpl[63:56]};
    // For the first PCI-X fragment, Byte Count plus the starting
    // offset describes just this packet. All later counts include the tail.
    wire [12:0] reported={raw_count==0,raw_count};
    wire bad_count=cpl[52] && !last ? reported+13'(dut.lower[id][1:0])!={length,2'b00} :
                                     reported!=dut.bytes_left[id];
    wire wrong_position=cpl[94:88]!=dut.lower[id] || bad_count;
    // Track the advertised boundary by the Tag on the actual NP header.
    wire [A-1:0] tx_id=dut.tx_tlp[T+48+:A];
    logic [TAGS-1:0] large_rcb;
    wire [10:0] after_dw=length+11'(dut.lower[id][6:2]);
    wire aligned=large_rcb[id] ? after_dw[4:0]==0 : after_dw[3:0]==0;
    wire wrong_split=length>dut.words[id] || (!last && !aligned) || (cpl[52] && dut.partial[id]);
    wire accepted=!wrong_size && !wrong_split && !wrong_position;
    always_ff @(posedge clk)
        if (issue) large_rcb[tx_id]<=ROOT_PORT || rcb_128;
    wire page=issue && req_op==MRD && req_len==1024 && (ROOT_PORT || rcb_128);
    logic started=0, last_page;
    always_ff @(posedge clk) begin
        started<=1;
        last_page<=rst_n && page;
    end
    // Mark one arbitrary timed-out Tag. Record the position of the
    // Completion FIFO tail relative to a free-running count of dequeues.
    // Later timeouts move the tail. Ordinary arrivals leave it alone.
    logic [A-1:0] watched;
    // Independently track the inclusive byte range still owed to one
    // arbitrary Tag. A zero-BE flush has a one-byte accounting span.
    logic [11:0] cursor, last_byte_in_page;
    logic [9:0] first_dw;
    wire [12:0] left=13'(last_byte_in_page)-13'(cursor)+1'b1;
    logic [1:0] first_index, last_index;
    wire [3:0] tail_be=req_len==1 ? req_first_be : req_last_be;
    always_comb begin
        first_index=0; last_index=0;
        for (int i=0;i<4;i++) begin
            if (req_first_be[3-i]) first_index=2'(3-i);
            if (tail_be[i]) last_index=2'(i);
        end
    end
    always_ff @(posedge clk) begin
        if (issue && tx_id==watched && req_op==MRD) begin
            first_dw<=req_addr[11:2];
            cursor<={req_addr[11:2],first_index};
            last_byte_in_page<={last_byte[11:2],last_index};
        end else if (cpl_valid && dut.cpl_ready && dut.push && id==watched)
            cursor<={cursor[11:2]+length[9:0],2'b00};
    end
    always_comb if (started && dut.busy[watched] && dut.op[watched]==MRD) begin
        assert(cursor[11:2]>=first_dw && cursor<=last_byte_in_page);
        assert(dut.partial[watched]==(cursor[11:2]!=first_dw));
        assert(dut.lower[watched]==cursor[6:0]);
        assert(dut.bytes_left[watched]==left);
        assert(dut.words[watched]==11'(last_byte_in_page[11:2])-11'(cursor[11:2])+1'b1);
    end

    logic [6:0] departures, tail;
    logic waiting;
    always_ff @(posedge clk) begin
        if (!started) watched<=watch_tag;
        if (!rst_n || !dl_up) begin
            departures<=0; tail<=0; waiting<=0;
        end else if (dut.cpl_timeout) begin
            tail<=departures+rx_cpl_level;
            waiting<=rx_cpl_level!=0 && (waiting || lowest(dut.expired)==watched);
        end else if (cpl_valid && dut.cpl_ready) begin
            departures<=departures+1'b1;
            if (departures+7'd1==tail) waiting<=0;
        end
    end
    always_comb if (started) begin
        assert(!dut.cpl_timeout || !dut.cpl_ready);
        assert(waiting==dut.held[watched]);
        if (waiting) begin
            assert(dut.older==tail-departures);
            assert(!issue || tx_id!=watched);
        end
    end

    // A received final Completion (including CRS) ends a wire request.
    // A queued retry starts another only at the next actual NP handshake.
    logic [TAGS-1:0] sent_tags;
    always_ff @(posedge clk)
        if (!rst_n || !dl_up) sent_tags<=0;
        else begin
            if (tx_valid[1] && tx_ready[1]) sent_tags[tx_id]<=1;
            if (dut.good && dut.final_part) sent_tags[id]<=0;
            if (dut.cpl_timeout) sent_tags[dut.timeout_id]<=0;
        end
    always_comb if (started) begin
        assert(sent_tags==(dut.cancel_all ? '0 : dut.busy & ~dut.retry));
        assert(wire_pending==(dl_up && |sent_tags));
        assert(transactions_pending==(|dut.busy));
        if (ROOT_PORT) cover(rst_n && tx_valid[1] && !tx_ready[1] && !wire_pending && dut.retry[tx_id]);
    end

    // The FIFO level already accounts for a dequeue on the issue edge.
    // Record the tail using the actual transmitted Tag, including retries.
    logic [6:0] issue_tail;
    logic prior;
    wire dequeue=cpl_valid && dut.cpl_ready;
    always_ff @(posedge clk)
        if (!rst_n || !dl_up) prior<=0;
        else if (tx_valid[1] && tx_ready[1] && tx_id==watched) begin
            issue_tail<=departures+dequeue+rx_cpl_level;
            prior<=rx_cpl_level!=0;
        end else if (dequeue && departures+7'd1==issue_tail) prior<=0;
    always_comb if (started && dut.busy[watched] && !dut.cancel) begin
        assert((dut.ahead[watched]!=0)==prior);
        if (prior) begin
            assert(dut.ahead[watched]==issue_tail-departures);
            if (id==watched) assert(!dut.matched);
            cover(dequeue && id==watched && dut.unexpected_cpl);
        end
    end

    // The RX FIFO resets on Link Down. Its level on the next edge
    // includes every admission and excludes the current dequeue.
    logic [6:0] rx_level;
    always_ff @(posedge clk)
        if (!rst_n || !dl_up) rx_level<=0;
        else rx_level<=rx_cpl_level;
    always_comb if (started && dl_up) begin
        assume(cpl_valid==(rx_level!=0));
        assume(rx_cpl_level<=64 && rx_cpl_level>=rx_level-dequeue);
    end

    // Count down from each transmitted request. A Configuration retry
    // gets its own wire budget while the caller keeps its original one.
    wire on_cfg=dut.op[watched]==CFG_RD || dut.op[watched]==CFG_WR;
    wire age_tick=on_cfg ? tick_us : cpl_tick_us;
    wire [19:0] limit=on_cfg ? 1000000 : 20000;
    logic [19:0] host_left, wire_left;
    wire sent=tx_valid[1] && tx_ready[1] && tx_id==watched;
    always_ff @(posedge clk) begin
        if (issue && tx_id==watched) begin
            host_left<=req_op==CFG_RD || req_op==CFG_WR ? 1000000 : 20000;
            wire_left<=req_op==CFG_RD || req_op==CFG_WR ? 1000000 : 20000;
        end else begin
            if (timeout_disable) host_left<=limit;
            else if (age_tick && host_left!=0) host_left<=host_left-1'b1;
            if (sent || timeout_disable) wire_left<=limit;
            else if (age_tick && wire_left!=0) wire_left<=wire_left-1'b1;
        end
    end

    // Compare two counts of remaining entries with the circular FIFO
    // offsets. Stop at the recorded tail even if arrivals continue.
    logic [6:0] at_host, at_wire;
    always_ff @(posedge clk) begin
        if (age_tick && host_left!=0) at_host<=rx_cpl_level;
        else if (dequeue && at_host!=0) at_host<=at_host-1'b1;
        if (age_tick && wire_left!=0) at_wire<=rx_cpl_level;
        else if (dequeue && at_wire!=0) at_wire<=at_wire-1'b1;
    end
    always_comb if (started && dut.busy[watched] && !dut.cancel) begin
        assert(dut.age[watched]<=limit && host_left==limit-dut.age[watched]);
        assert(wire_left==host_left+dut.restart[watched] && wire_left<=limit);
        if (host_left==0) begin
            if (dut.slots[watched]!=0) begin
                assert(at_host==dut.cutoff[watched]-dut.consumed && at_host<=rx_level);
                assert(dut.expired[watched]==(dut.cancelled[watched] ||
                       (!timeout_disable && (dut.retry[watched] || at_host==0))));
            end else assert(dut.expired[watched]==(!timeout_disable && wire_left==0 && at_wire==0));
            if (ROOT_PORT && wire_left==0) begin
                assert(at_wire==dut.wire_cutoff[watched]-dut.consumed && at_wire<=rx_level);
                if (dut.slots[watched]!=0) assert(at_host<=at_wire);
            end
            if (dut.expire && dut.timeout_id==watched)
                assert(dut.cpl_timeout==(!dut.retry[watched] &&
                       (!ROOT_PORT || (wire_left==0 && at_wire==0))));
        end
    end

    // Select a response slot. Count Posted departures until the recorded
    // predecessor has passed, including a departure on the enqueue edge.
    logic [5:0] slot;
    logic [3:0] posts, release_at;
    logic blocked;
    wire [5:0] distance=slot-dut.rp;
    always_ff @(posedge clk) begin
        if (!started) slot<=watch_slot;
        if (!rst_n) posts<=0;
        else if (rx_post_pop) posts<=posts+1'b1;
        if (dut.enqueue && dut.wp==slot) begin
            release_at<=posts+rx_cpl_prior;
            blocked<=dut.good && rx_cpl_prior>rx_post_pop;
        end else if (rx_post_pop && posts+4'd1==release_at) blocked<=0;
    end
    always_comb cover(started && rst_n && dut.enqueue && dut.wp==slot &&
                      dut.good && rx_post_pop && rx_cpl_prior==1);
    always_comb if (started && distance<dut.queued) begin
        if (!consume || distance!=0) assert(!dut.enqueue || dut.wp!=slot);
        if (blocked) assert(posts!=release_at);
        assert(dut.prior[slot]==(blocked ? release_at-posts : 4'd0));
        if (distance==0) begin
            assert(rsp_valid==(!blocked && (ROOT_PORT || dl_up)));
            cover(blocked && rx_post_pop && posts+4'd1==release_at);
        end
    end

    // Remember the last write to an arbitrary slot, even after a pop.
    // The storage proof varies pointers and write data independently.
    if (DATA) begin : storage
        logic tracked=0;
        logic [MAX_PAYLOAD*8+51:0] saved;
        always_ff @(posedge clk) begin
            if (!started || !rst_n || (!ROOT_PORT && !dl_up)) tracked<=0;
            else if (dut.enqueue && dut.wp==slot) begin
                tracked<=1;
                saved<={dut.response_meta,dut.response_data};
            end
        end
        wire same_slot=!tracked || (saved=={dut.response_info[slot],dut.response_payload[slot]} &&
            (dut.rp!=slot || saved=={dut.rsp_cookie,dut.rsp_status,dut.rsp_len,dut.rsp_byte_count,
                                     dut.rsp_lower,dut.rsp_last,dut.rsp_poisoned,dut.rsp_data}));
        wire overwrite=tracked && rst_n && (ROOT_PORT || dl_up) && dut.enqueue && dut.wp==slot &&
                       dut.rp==slot && dut.response_data!=saved[MAX_PAYLOAD*8-1:0];
    end

    // Keep the response identity through application stalls, even
    // when the same Tag has already issued a different read.
    if (MAX_PAYLOAD==4096) begin : delivery
        logic [15:0] token;
        logic tracked, short_count;
        logic [51:0] expected;
        always_ff @(posedge clk) begin
            if (issue && tx_id==watched) token<=req_cookie;
            if (!rst_n || (!ROOT_PORT && !dl_up)) tracked<=0;
            else if (dut.enqueue && dut.wp==slot) begin
                tracked<=read_part && accepted && id==watched;
                short_count<=cpl[52] && !last;
                expected<={token,SC,length,left,cursor[6:0],last,cpl[22]};
            end else if (consume && slot==dut.rp) tracked<=0;
        end
        always_comb if (started) begin
            if (dut.busy[watched]) assert(dut.cookie[watched]==token);
            if (tracked) begin
                assert(distance<dut.queued);
                assert(dut.response_info[slot]==expected);
                cover(rst_n && distance==0 && blocked && rx_post_pop);
                if (distance==0 && rsp_valid) begin
                    cover(rst_n && !rsp_ready && short_count);
                    assert({dut.rsp_cookie,dut.rsp_status,dut.rsp_len,dut.rsp_byte_count,
                            dut.rsp_lower,dut.rsp_last,dut.rsp_poisoned}==expected);
                    cover(rst_n && rsp_ready && short_count && dut.busy[watched] &&
                          dut.op[watched]==MRD && token!=expected[51:36]);
                end
            end
        end
    end

    if (ROOT_PORT) begin : crs
        // Keep a CRS retry queued until its NP handshake or local abort.
        logic [TAGS-1:0] pending, owed;
        always_ff @(posedge clk) begin
            if (!rst_n) begin pending<=0; owed<=0; end
            else begin
                if (tx_valid[1] && tx_ready[1]) pending[tx_id]<=0;
                if (dut.expire) pending[dut.timeout_id]<=0;
                if (dut.retry_cfg) pending[id]<=1;
                if (issue) owed[tx_id]<=1;
                if (dut.push && (dut.expire || dut.final_part)) owed[dut.finish_id]<=0;
            end
        end
        for (genvar i=0;i<TAGS;i++) begin
            wire [7:0] bus_num=dut.cfg_packet[i][71:64];
            always_comb if (started && dut.busy[i]) begin
                if (dut.op[i]==CFG_RD || dut.op[i]==CFG_WR) begin
                    assert(dut.cfg_packet[i][55:48]==8'(i));
                    if (pending[i])
                        assert(dut.cancelled[i]==(dut.cancel || d3hot || secondary_bus==0 ||
                               bus_num<secondary_bus || bus_num>subordinate_bus ||
                               (bus_num==secondary_bus && dut.cfg_packet[i][79:75]!=0)));
                    assert(dut.slots[i]==owed[i]);
                    assert(dut.restart[i]<=dut.age[i] && dut.age[i]<=1000000);
                end else begin
                    assert(!pending[i] && owed[i] && dut.restart[i]==0);
                    if (dut.age[i]!=0) assert(dut.cutoff[i]==dut.wire_cutoff[i]);
                end
                if (!owed[i]) assert(!pending[i]);
            end
        end
        // Capture the first wire request, independently of the retry RAM.
        logic [127:1] saved_cfg;
        logic [10:0] saved_len;
        always_ff @(posedge clk)
            if (issue && tx_id==watched) begin
                saved_cfg<=dut.tx_tlp[T+1+:127];
                saved_len<=dut.tx_len[21:11];
            end
        always_comb if (started && dut.busy[watched] && on_cfg) begin
            assert(dut.cfg_packet[watched][127:1]==saved_cfg);
            assert(saved_len==(dut.op[watched]==CFG_WR ? 4 : 3));
            if (pending[watched])
                assert(dut.expired[watched]==(dut.cancelled[watched] ||
                       (!timeout_disable && host_left==0)));
        end
        wire [TAGS-1:0] eligible=pending & ~dut.expired;
        wire [A-1:0] pick=lowest(eligible);
        wire [127:0] header=dut.cfg_packet[pick];
        wire [7:0] target=header[71:64];
        logic changing, old_type;
        logic [A-1:0] changed_id;
        always_ff @(posedge clk) begin
            changing<=rst_n && dl_active && |eligible && !tx_valid[1] && wire_pending;
            changed_id<=pick;
            old_type<=header[0];
        end
        always_comb if (started) begin
            assert(dut.retry==pending);
            assert((owed & ~dut.busy)==0);
            if (dut.push && !dut.expire) assert(owed[dut.finish_id]);
            if (dut.expire) begin
                assert(dut.push==owed[dut.timeout_id]);
                if (pending[dut.timeout_id]) assert(!dut.cpl_timeout && dut.retire);
                if (dut.extend_wire) assert(dut.push && !dut.retire && !dut.cpl_timeout);
            end
            if (dut.good && !owed[id])
                assert(dut.retire && !dut.push && !dut.retry_cfg);
            if (d3hot) begin
                assert(tx_valid==0);
                assert((pending & ~dut.expired)==0);
                cover(dl_active && |pending);
            end
            cover(rst_n && dl_active && absent && dut.local_ur && dut.unexpected_cpl);
            if (|eligible) begin
                assert(secondary_bus!=0 && secondary_bus<=target && target<=subordinate_bus);
                if (target==secondary_bus) assert(header[79:75]==0);
                assert(tx_valid[1]==(dl_active && header[0]==(target!=secondary_bus)));
                if (tx_valid[1]) begin
                    assert(tx_id==pick && dut.tx_tlp[T+:128]==header);
                    assert(dut.tx_len[21:11]==(dut.op[pick]==CFG_WR ? 4 : 3));
                end
                cover(rst_n && changing && pick==changed_id && header[0]!=old_type &&
                      wire_pending && tx_valid[1] && tx_ready[1]);
                cover(rst_n && tx_valid[1] && tx_ready[1] && dut.expire && dut.push &&
                      pending[dut.timeout_id] && dut.cancelled[dut.timeout_id]);
                cover(!dl_active && tx_ready[1]);
            end
        end
    end

    // prefix[i] tracks reservations for Tags below i. Prove conservation
    // at every boundary, using the hardware's actual total at the far end.
    wire [6:0] prefix[0:TAGS];
    assign prefix[0]=0;
    assign prefix[TAGS]=dut.reserved;
    for (genvar i=1;i<TAGS;i++) begin : ledger
        logic [6:0] count;
        wire [6:0] add=issue && dut.free_id<i ? (req_op==MRD ? blocks : 1) : 0;
        wire [6:0] sub=dut.push && dut.finish_id<i ?
                       (dut.retire ? 7'(dut.slots[dut.finish_id]) : 1) : 0;
        always_ff @(posedge clk)
            if (!rst_n || (!ROOT_PORT && !dl_up)) count<=0;
            else count<=count+add-sub;
        assign prefix[i]=count;
    end
    for (genvar i=0;i<TAGS;i++) begin : reservation
        wire [7:0] cost=dut.busy[i] ? 8'(dut.slots[i]) : 0;
        // Round the remaining byte span up to a DW, including bytes
        // skipped at the first address. This also rules out count wrap.
        wire [13:0] span=14'(dut.bytes_left[i])+14'(dut.lower[i][1:0])+3;
        // Count all RCB regions still touched by the unreturned DWs.
        wire [10:0] final_dw=11'(dut.lower[i][6:2])+dut.words[i]-1'b1;
        wire [6:0] regions=large_rcb[i] ? 7'(final_dw>>5)+1'b1 :
                             7'(final_dw>>4)+1'b1-7'(dut.lower[i][6]);
        always_comb if (started) begin
            assert({1'b0,prefix[i+1]}=={1'b0,prefix[i]}+cost);
            if (dut.busy[i]) begin
                if (!ROOT_PORT) assert(dut.op[i]==MRD && !dut.retry[i] && dut.restart[i]==0);
                if (!ROOT_PORT || (dut.op[i]!=CFG_RD && dut.op[i]!=CFG_WR)) assert(cost!=0);
                if (dut.op[i]==MRD) assert(cost>=regions);
                assert(dut.bytes_left[i]>=1 && dut.bytes_left[i]<=4096);
                assert(dut.words[i]<=1024 && span[13:2]==dut.words[i]);
            end
        end
    end
    always_comb begin
        if (!started) assume(!rst_n);
        assume(!dl_active || dl_up);
        if (started) begin
            assert((dut.held & dut.busy)==0);
            assert((dut.older==0)==(dut.held==0));
            assert(dut.free_id==lowest(~(dut.busy | dut.held)));
            assert(dut.retry_id==lowest(dut.retry & ~dut.expired));
            assert(dut.timeout_id==lowest(dut.expired));
            assert(occupancy<=64);
            assert(dut.wp==dut.rp+dut.queued[5:0]);
            assert((dut.retry & ~dut.busy)==0);
            assert(!dut.enqueue || consume || dut.queued<64);
            assert(!(dut.local_ur && dut.push));
            if ((absent || (ROOT_PORT && d3hot)) && req_valid && req_ready && !req_error)
                assert(dut.local_ur && !tx_valid[1]);
            assert(dut.allocate==issue);
            assert(((dut.wide_rcb ^ large_rcb) & dut.busy)==0);
            cover(rst_n && last_page && page && dut.reserved==32 && !dut.push);
            // The wire format alone rules out a payload on any failed
            // Completion, including reserved status and stale Tag values.
            if (dequeue && cpl[6] && |cpl[55:53]) begin
                assert(dut.malformed_cpl);
                cover(rst_n && cpl[7:0]==CPLD && cpl[55:53]==UR && cpl[15] && !dut.bad_size);
                if (ROOT_PORT)
                    cover(rst_n && cpl[7:0]==CPLD && cpl[55:53]==CRS && dut.retry[id] &&
                          {cpl[15],cpl[11],cpl[87:80]}==10'(id) && !dut.bad_size &&
                          {cpl[71:64],cpl[79:72]}==dut.source[id] &&
                          tx_valid[1] && dut.retry_id==id && !tx_ready[1]);
            end
            assert(!(dut.unexpected_cpl && dut.malformed_cpl));
            if (dut.unexpected_cpl || dut.malformed_cpl)
                assert(!dut.push && !dut.retry_cfg && !dut.retire);
            if (read_part) begin
                assert(dut.malformed_cpl==(wrong_size || wrong_split));
                assert(dut.unexpected_cpl==(!wrong_size && !wrong_split && wrong_position));
                assert(dut.push==accepted);
                if (accepted) assert(dut.enqueue);
                assert(dut.retire==(accepted && last));
                if (!cpl[52] && last && length<=32 && !too_large) begin
                    cover(!wrong_size && wrong_position && dut.partial[id]);
                    cover(cpl[23] && cpl_len==length+3 && !wrong_position);
                    cover(!cpl[23] && cpl_len==length+4 && !wrong_position);
                end
                cover(!cpl[52] && !wrong_size && !wrong_position && !last && !aligned && length<dut.words[id]);
                cover(cpl[52] && dut.partial[id] && last && !wrong_size && !wrong_position);
                cover(cpl[52] && accepted && !last && reported==1 && dut.lower[id]==127);
                if (MAX_PAYLOAD==4096) begin
                    cover(accepted && mps==5 && length==1024);
                    cover(accepted && mps>=1 && !last && length==33 && dut.lower[id]==127 && large_rcb[id]);
                    cover(accepted && last && dut.partial[id] && dut.slots[id]>1);
                end
                cover(!cpl[52] && cpl[23] && dut.retire && length==32);
            end
            if (issue) begin
                assert(tx_valid[1] && tx_ready[1] && !dut.busy[dut.free_id] && !dut.held[tx_id]);
                assert(dut.need==(req_op==MRD ? blocks : 1));
                assert(occupancy+dut.need<=8'd64+consume);
            end
            if (dut.push) begin
                assert(dut.busy[dut.finish_id]);
                if (!dut.retire && !dut.expire) assert(dut.slots[dut.finish_id]>1);
            end
        end
    end
endmodule
