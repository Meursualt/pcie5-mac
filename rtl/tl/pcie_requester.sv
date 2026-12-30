// Non-posted requests reserve the worst-case number of returned packets
// before transmission. A stalled application never consumes peer credits
// for Completions; it simply prevents the next reservation.
module pcie_requester #(
    parameter bit ROOT_PORT=0,
    parameter int MAX_PAYLOAD=128, TAGS=8, CPL_DEPTH=64, RX_DEPTH=8,
    localparam int W=MAX_PAYLOAD*8, TLP_W=W+160
) (
    input  logic clk, rst_n, tick_us, cpl_tick_us, dl_active, dl_up,
    input  logic [15:0] bdf,
    input  logic bus_master, memory_enable, io_enable, isa_enable, d3hot, timeout_disable, rcb_128,
    input  logic [2:0] mps, mrrs,
    input  logic [7:0] secondary_bus, subordinate_bus,
    input  logic [31:0] io_base, io_limit, mem_window, pref_window, pref_upper_base, pref_upper_limit,
    input  logic req_valid,
    input  logic [2:0] req_op,
    input  logic [63:0] req_addr,
    input  logic [15:0] req_target, req_cookie,
    input  logic [10:0] req_len,
    input  logic [3:0] req_first_be, req_last_be,
    input  logic [W-1:0] req_data,
    output logic req_ready, req_error,
    output logic rsp_valid,
    input  logic rsp_ready,
    output logic [15:0] rsp_cookie,
    output logic [2:0] rsp_status,
    output logic [10:0] rsp_len,
    output logic [12:0] rsp_byte_count,
    output logic [6:0] rsp_lower,
    output logic rsp_last, rsp_poisoned,
    output logic [W-1:0] rsp_data,
    output logic [1:0] tx_valid,
    input  logic [1:0] tx_ready,
    output logic [2*TLP_W-1:0] tx_tlp,
    output logic [21:0] tx_len,
    input  logic cpl_valid, cpl_oversize,
    input  logic [$clog2(CPL_DEPTH):0] rx_cpl_level,
    input  logic [$clog2(RX_DEPTH):0] rx_cpl_prior,
    input  logic rx_post_pop,
    output logic cpl_ready,
    input  logic [TLP_W-1:0] cpl,
    input  logic [10:0] cpl_len,
    output logic transactions_pending, wire_pending, unexpected_cpl, malformed_cpl, cpl_timeout
);
    import pcie_tlp_pkg::*;
    localparam int A=$clog2(TAGS), Q=$clog2(CPL_DEPTH);
    // Size storage for the smallest legal RCB. Software can tell an
    // Endpoint that its host uses 128 bytes (Base 5.0 2.3.1.1).
    localparam int RCB_DW=ROOT_PORT ? 32 : 16;
    localparam int SLOT_W=$clog2(1024/RCB_DW+1);
    if (TAGS<2 || TAGS>32 || (TAGS & (TAGS-1))!=0 || CPL_DEPTH<1024/RCB_DW ||
        (CPL_DEPTH & (CPL_DEPTH-1))!=0) initial $fatal(1,"Invalid requester capacity");

    logic [TAGS-1:0] busy, retry, expired, partial, wide_rcb;
    logic cancel_all;
    wire disconnected=ROOT_PORT && !dl_up;
    wire cancel=disconnected || cancel_all;
    logic [15:0] cookie[0:TAGS-1], source[0:TAGS-1];
    logic [2:0] op[0:TAGS-1];
    logic [10:0] words[0:TAGS-1];
    logic [12:0] bytes_left[0:TAGS-1];
    logic [6:0] lower[0:TAGS-1];
    logic [SLOT_W-1:0] slots[0:TAGS-1];
    localparam logic [19:0] CFG_US=20'd1000000;
    // CRS ends the prior attempt (2.3.2). At the application deadline,
    // the time of the latest retry is exactly its remaining budget (2.8).
    logic [19:0] age[0:TAGS-1], restart[0:TAGS-1];
    logic [127:0] cfg_packet[0:TAGS-1];
    logic [Q:0] reserved, queued;
    logic [Q-1:0] rp, wp;
    // Both arrays share one enqueue, read pointer and write pointer.
    logic [51:0] response_info[0:CPL_DEPTH-1];
    logic [W-1:0] response_payload[0:CPL_DEPTH-1];
    logic [$clog2(RX_DEPTH):0] prior[0:CPL_DEPTH-1];
    wire posted=req_op==MWR;
    wire mem=req_op==MRD || posted;
    wire cfg=req_op==CFG_RD || req_op==CFG_WR;
    function automatic logic cfg_bus(input logic [7:0] target, secondary, subordinate);
        return secondary!=0 && target>=secondary && target<=subordinate;
    endfunction
    wire type1=req_target[15:8]!=secondary_bus;
    // Base 5.0 5.3.1, 7.3.3. The bridge checks its power state before
    // converting a downstream configuration access to Type 0.
    wire bridge_asleep=ROOT_PORT && d3hot;
    wire local_only=disconnected || bridge_asleep || (ROOT_PORT && cfg && !type1 && req_target[7:3]!=0);
    wire routed=mem_downstream(req_addr,mem_window,pref_window,pref_upper_base,pref_upper_limit);
    wire cross_page={1'b0,req_addr[11:0]}+{req_len,2'b0}>4096;
    wire [10:0] limit_dw=posted ? 11'd32<<mps : 11'd32<<mrrs;
    wire wide=ROOT_PORT || rcb_128;
    wire [SLOT_W-1:0] need=req_op!=MRD ? 1 :
        wide ? SLOT_W'((req_addr[6:2]+req_len+31)/32) : SLOT_W'((req_addr[5:2]+req_len+15)/16);
    // A response accepted on this edge frees one slot for a new request.
    wire pop=rsp_valid && rsp_ready;
    wire [Q+1:0] capacity=(Q+2)'(CPL_DEPTH)+(Q+2)'(pop);
    wire has_space=(Q+2)'(reserved)+(Q+2)'(queued)+(Q+2)'(need)<=capacity;
    wire have_retry=|(retry & ~expired);
    logic bad_route;
    always @* begin
        if (mem) bad_route=|{cross_page,req_len>limit_dw,
                            ROOT_PORT ? !memory_enable || !routed : !bus_master};
        else if (cfg) bad_route=!ROOT_PORT || req_len!=1 || |req_addr[63:12] ||
                        !cfg_bus(req_target[15:8],secondary_bus,subordinate_bus);
        else bad_route=!ROOT_PORT || !io_enable || req_op>IO_WR ||
                       req_len!=1 || !io_downstream(req_addr,io_base,io_limit,isa_enable);
    end
    wire legal=&{ROOT_PORT || !d3hot,req_addr[1:0]==0,req_len!=0,req_len<=1024,!bad_route,
                 legal_be(req_len,req_addr[2],req_first_be,req_last_be)};
    wire [12:0] request_bytes=mem ? byte_count(req_len,req_first_be,req_last_be) : 13'd4;
    wire [6:0] request_lower=mem ? {req_addr[6:2],first_offset(req_first_be)} : 7'd0;
    // Extract the lowest set bit once and encode its index in parallel.
    // With 32 Tags this avoids a chain of 32 priority multiplexers.
    function automatic logic [A-1:0] first(input logic [TAGS-1:0] mask);
        logic [31:0] bit0;
        bit0=32'(mask & -mask);
        return A'({|bit0[31:16],|(bit0 & 32'hff00ff00),|(bit0 & 32'hf0f0f0f0),
                   |(bit0 & 32'hcccccccc),|(bit0 & 32'haaaaaaaa)});
    endfunction
    wire [TAGS-1:0] cancelled;
    // A Completion accepted by the deadline may be behind another
    // Completion. Stop at that FIFO tail, even under continuous arrivals.
    logic [Q:0] consumed, cutoff[0:TAGS-1], wire_cutoff[0:TAGS-1];
    wire [TAGS-1:0] due, wire_done, advance;
    for (genvar i=0;i<TAGS;i++) begin
        // A CRS retry is a new request. Recheck its destination without
        // disturbing any request still on the wire (2.3.2, 7.3.1, 7.3.3).
        wire [7:0] bus_num=cfg_packet[i][71:64];
        wire absent=bus_num==secondary_bus && |cfg_packet[i][79:75];
        assign cancelled[i]=cancel ? busy[i] : retry[i] && (bridge_asleep || absent ||
                            !cfg_bus(bus_num,secondary_bus,subordinate_bus));
        wire config_access=op[i]==CFG_RD || op[i]==CFG_WR;
        assign advance[i]=config_access ? tick_us : cpl_tick_us;
        assign due[i]=age[i]>=(config_access ? CFG_US : 20'd20000);
        assign wire_done[i]=!ROOT_PORT || (restart[i]==0 && consumed==wire_cutoff[i]);
        assign expired[i]=cancelled[i] || (busy[i] && !timeout_disable && due[i] &&
            (ROOT_PORT && slots[i]==0 ? wire_done[i] : retry[i] || consumed==cutoff[i]));
    end
    logic [TAGS-1:0] held;
    logic [Q:0] older;
    wire [TAGS-1:0] available=~(busy | held);
    wire [A-1:0] free_id=first(available);
    wire [A-1:0] retry_id=first(retry & ~expired);
    wire [A-1:0] timeout_id=first(expired);
    // Withdraw a stalled offer for one cycle before changing Type.
    wire retry_type1=cfg_packet[retry_id][71:64]!=secondary_bus;
    wire reroute=have_retry && cfg_packet[retry_id][0]!=retry_type1;

    wire [127:0] header=request_header(req_op,req_addr,req_target,bdf,type1,
        posted ? 8'b0 : 8'(free_id),req_len,req_first_be,req_last_be);
    wire [TLP_W-1:0] outbound=req_op[0] ?
        (header[5] ? TLP_W'({req_data,header}) : TLP_W'({req_data,header[95:0]})) : TLP_W'(header);
    wire [10:0] length=packet_dw(header[31:0]);
    wire np_room=|available && has_space && !have_retry && !cancel_all && !local_only;
    assign tx_valid[0]=&{req_valid,dl_active,!bridge_asleep,legal,posted};
    assign tx_valid[1]=dl_active && (have_retry ? !reroute : req_valid && legal && !posted && np_room);
    assign tx_tlp[0+:TLP_W]=outbound;
    assign tx_tlp[TLP_W+:TLP_W]=have_retry ? TLP_W'(cfg_packet[retry_id]) : outbound;
    assign tx_len[10:0]=length;
    assign tx_len[21:11]=have_retry ? (op[retry_id]==CFG_WR ? 11'd4 : 11'd3) : length;
    wire local_slot=busy==0 && (Q+2)'(queued)<capacity;
    assign req_ready=local_only ? (!legal || posted || local_slot) :
        dl_active && (!legal || (posted ? tx_ready[0] : (np_room && tx_ready[1])));
    assign req_error=req_valid && req_ready && (!legal || (local_only && posted));
    assign transactions_pending=|busy;
    // Device Status counts issued requests. PM also waits for queued CRS retries.
    assign wire_pending=dl_up && !cancel_all && |(busy & ~retry);
    wire request_np=req_valid && legal && !posted;
    wire local_ur=request_np && local_only && local_slot;
    wire allocate=request_np && !local_only && req_ready;

    // Validate a Completion against the live tag, including a split read's
    // remaining byte count and the address of its next enabled byte.
    wire [9:0] tag={cpl[15],cpl[11],cpl[87:80]};
    wire [A-1:0] id=tag[A-1:0];
    wire [2:0] raw_status=cpl[55:53];
    wire [2:0] status=(raw_status==3 || raw_status>4) ? UR : raw_status;
    wire has_data=cpl[6];
    wire [10:0] count=has_data ? length_dw(cpl[31:0]) : 0;
    wire [11:0] bc={cpl[51:48],cpl[63:56]};
    wire [12:0] remaining=bc==0 ? 13'd4096 : {1'b0,bc};
    wire [6:0] lo=cpl[94:88];
    wire is_cfg=op[id]==CFG_RD || op[id]==CFG_WR;
    wire read_mem=op[id]==MRD;
    wire final_part=status!=SC || !read_mem || words[id]==count;
    // Derive the split boundary from the request. A misplaced
    // Completion must not turn a legal split into a length fault.
    wire [6:0] next_lo={lower[id][6:2],2'b0}+7'(count*4);
    wire [12:0] covered={count,2'b0}-13'(lower[id][1:0]);
    // CRS retires the wire request. Its replacement becomes outstanding
    // when the retry is issued, even though it uses the same local tag.
    // rx_cpl_level includes arrivals and excludes the dequeue on the
    // issue edge. None of that FIFO prefix belongs to the new request.
    logic [Q:0] ahead[0:TAGS-1];
    wire [A-1:0] tx_id=have_retry ? retry_id : free_id;
    wire matched=tag<10'(TAGS) && busy[id] && !retry[id] && ahead[id]==0 &&
                 swap16(cpl[79:64])==source[id];
    wire bad_size=MAX_PAYLOAD==128 ? malformed_packet(cpl[31:0],cpl_len,mps) :
                  packet_dw(cpl[31:0])!=cpl_len || cpl_oversize;
    // A failed Completion cannot carry data, even for an unknown Tag.
    // Report Malformed before Unexpected (2.3.2, 6.2.3.2.3).
    wire bad_packet=bad_size || (has_data && status!=SC);
    wire bad_len=status==SC && has_data==op[id][0];
    // A PCI-X bridge may report just the first fragment's byte count.
    // The application sees the same remaining-count convention throughout.
    wire bcm=cpl[52];
    wire invalid_bcm=bcm && (!read_mem || !has_data || partial[id]);
    wire [12:0] expected_bytes=bcm && !final_part ? covered : bytes_left[id];
    wire misplaced=lo!=lower[id] || remaining!=expected_bytes;
    wire aligned=next_lo[5:0]==0 && (!wide_rcb[id] || !next_lo[6]);
    wire bad_split=has_data && (count>words[id] || (!final_part && (!aligned || slots[id]<=1)));
    wire malformed=cpl[7:0]!=(has_data ? CPLD : CPL) || cpl[14:12]!=0 || cpl[21:20]!=0 || bad_len ||
                   invalid_bcm || bad_split || (status==CRS && !is_cfg) || (!read_mem && misplaced);
    // One queue write port. A timeout takes a bounded turn even when
    // unrelated tags have a continuous stream of successful Completions.
    wire expire=|expired;
    assign cpl_ready=dl_up && !expire;
    wire take=cpl_valid && cpl_ready;
    wire [Q:0] tail=consumed+take+rx_cpl_level;
    // Section 2.3.2, note 28. A Memory Read Completion with only
    // Byte Count / Lower Address mismatches can be a late fragment.
    assign malformed_cpl=take && (bad_packet || (matched && malformed));
    assign unexpected_cpl=take && !malformed_cpl && (!matched || misplaced);
    wire good=take && matched && !bad_packet && !malformed && !misplaced;
    wire [A-1:0] finish_id=expire ? timeout_id : id;
    // A live Tag with zero slots has already answered the application.
    wire draining=ROOT_PORT && slots[finish_id]==0;
    wire deadline=expire && !cancelled[timeout_id];
    wire outstanding=deadline && !retry[timeout_id];
    wire extend_wire=outstanding && !wire_done[timeout_id];
    wire retry_cfg=good && status==CRS && !draining;
    wire push=!draining && (expire || (good && status!=CRS));
    wire enqueue=push || local_ur;
    wire retire=(expire && !extend_wire) || (good && !retry_cfg && final_part);
    wire [SLOT_W-1:0] freed=retire ? slots[finish_id] : SLOT_W'(push);
    // Keep delivery behind older Posted traffic (Table 2-40, D2a).
    // An accepted Completion can be validated while its response waits.
    assign rsp_valid=queued!=0 && prior[rp]==0 && (dl_up || ROOT_PORT);
    assign {rsp_cookie,rsp_status,rsp_len,rsp_byte_count,rsp_lower,rsp_last,rsp_poisoned}=response_info[rp];
    assign rsp_data=response_payload[rp];
    assign cpl_timeout=outstanding && !extend_wire;
    // Old Completions can arrive during timeout arbitration. Keep expired
    // Tags out of allocation until that FIFO prefix has retired (2.3.2).
    // Each timeout includes arrivals on its own edge.
    always_ff @(posedge clk) begin
        if (!rst_n || !dl_up) begin
            held<=0; older<=0;
        end else if (cpl_timeout) begin
            held<=rx_cpl_level!=0 ? held | (TAGS'(1)<<timeout_id) : '0;
            older<=rx_cpl_level;
        end else if (take && older!=0) begin
            older<=older-1'b1;
            if (older==1) held<=0;
        end
    end

    // Select one response before writing the FIFO. Local failures and
    // timeouts carry no payload, even if a Completion is on the input.
    wire [51:0] response_meta=local_ur ?
        {req_cookie,UR,11'b0,request_bytes,request_lower,1'b1,1'b0} :
        expire ? {cookie[timeout_id],deadline ? TIMEOUT : UR,11'b0,bytes_left[timeout_id],
                  lower[timeout_id],1'b1,1'b0} :
                 {cookie[id],status,count,bytes_left[id],lo,final_part,has_data && cpl[22]};
    // Failed configuration reads return all ones in DW 0 only.
    wire absent_read=local_ur ? req_op==CFG_RD :
                     expire ? !deadline && op[timeout_id]==CFG_RD : op[id]==CFG_RD && status!=SC;
    // One mask bit per DW, including the full 1024-DW case.
    localparam int DW=MAX_PAYLOAD/4;
    wire [DW-1:0] keep_dw=local_ur || expire ? '0 : ({DW{1'b1}} >> (DW-32'(count)));
    wire [W-1:0] response_data;
    for (genvar d=0;d<DW;d++)
        assign response_data[32*d+:32]=(cpl[96+32*d+:32] & {32{keep_dw[d]}}) |
                                       {32{d==0 && absent_read}};

    always_ff @(posedge clk) begin
        if (!rst_n || (!ROOT_PORT && !dl_up)) begin
            busy<=0; retry<=0; rp<=0; wp<=0; queued<=0; reserved<=0; cancel_all<=0; consumed<=0;
        end else begin
            // On DL_Down only Tags still owing a response enqueue a UR.
            cancel_all<=cancel && |busy;
            if (take) consumed<=consumed+1'b1;
            if (allocate) begin
                busy[free_id]<=1;
                partial[free_id]<=0;
                cookie[free_id]<=req_cookie;
                source[free_id]<=bdf;
                op[free_id]<=req_op;
                words[free_id]<=req_len;
                slots[free_id]<=need;
                wide_rcb[free_id]<=wide;
                bytes_left[free_id]<=request_bytes;
                lower[free_id]<=request_lower;
                if (cfg) cfg_packet[free_id]<=outbound[127:0];
            end
            for (int i=0;i<TAGS;i++) begin
                if (tx_valid[1] && tx_ready[1] && tx_id==A'(i)) ahead[i]<=rx_cpl_level;
                else if (take && ahead[i]!=0) ahead[i]<=ahead[i]-1'b1;
                if (timeout_disable || (allocate && free_id==A'(i))) begin
                    age[i]<=0;
                    restart[i]<=0;
                end else if (advance[i] && busy[i]) begin
                    if (!due[i]) begin
                        age[i]<=age[i]+1'b1;
                        cutoff[i]<=tail;
                    end else if (restart[i]!=0) restart[i]<=restart[i]-1'b1;
                    // The wire deadline can arrive while the earlier
                    // application cutoff is still waiting for its turn.
                    if (!due[i] || restart[i]!=0) wire_cutoff[i]<=tail;
                end
            end
            if (reroute) cfg_packet[retry_id][0]<=retry_type1;
            if (have_retry && tx_valid[1] && tx_ready[1]) begin
                retry[retry_id]<=0;
                restart[retry_id]<=timeout_disable ? '0 : age[retry_id]+20'(tick_us);
            end
            if (retry_cfg) retry[id]<=1;
            if (extend_wire) slots[timeout_id]<=0;
            else if (retire) begin busy[finish_id]<=0; retry[finish_id]<=0; end
            else if (push) begin
                partial[id]<=1;
                words[id]<=words[id]-count;
                lower[id]<=next_lo;
                bytes_left[id]<=bytes_left[id]-covered;
                slots[id]<=slots[id]-1'b1;
            end
            reserved<=reserved+(allocate ? (Q+1)'(need) : '0)-(Q+1)'(freed);
            queued<=queued+enqueue-pop;
            if (pop) rp<=rp+1'b1;
            if (rx_post_pop)
                for (int i=0;i<CPL_DEPTH;i++)
                    if (prior[i]!=0) prior[i]<=prior[i]-1'b1;
            if (enqueue) begin
                wp<=wp+1'b1;
                prior[wp]<=local_ur || expire ? '0 : rx_cpl_prior-(rx_post_pop && rx_cpl_prior!=0);
                response_info[wp]<=response_meta;
                response_payload[wp]<=response_data;
            end
        end
    end
endmodule
