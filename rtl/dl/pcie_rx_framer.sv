// Parse by negotiated lane width. Shift history once per beat. Each end
// position selects a complete TLP. Several packets can finish on an x16 beat.
module pcie_rx_framer #(
    parameter int LANES=4, PIPE_WIDTH=32, MAX_PAYLOAD=128,
    localparam int BYTES=LANES*PIPE_WIDTH/8, TLP_W=8*(MAX_PAYLOAD+20),
    localparam int NT=(BYTES+19)/20, ND=(BYTES+7)/8
) (
    input  logic clk, rst_n, clear, legacy,
    input  logic [4:0] link_width,
    input  logic valid, block_start, os_boundary,
    input  logic [BYTES*8-1:0] data,
    input  logic [BYTES-1:0] data_k,
    output logic [NT-1:0] tlp_valid, bad_tlp,
    output logic [NT*TLP_W-1:0] tlp,
    output logic [NT*11-1:0] dwords,
    output logic [NT*12-1:0] seq,
    output logic [ND-1:0] dllp_valid,
    output logic [ND*32-1:0] dllp,
    output logic bad_dllp, framing_error, expect_os, stream_end, receiving_tlp, interrupted_tlp, near_end,
    output logic [LANES-1:0] framing_lane
);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    localparam int B=PIPE_WIDTH/8, HIST=TLP_W/8+8;
    localparam int P=$clog2(BYTES+1), T=$clog2(NT+1);
    localparam logic [2:0] TOKEN=0, LEGACY_TLP=1, DLLP_BODY=2, STP_HEADER=3,
        TLP_BODY=4, EDB_BODY=5, DISCARD=6;
    typedef struct packed {
        logic [2:0] mode;
        logic [12:0] count;
        logic [10:0] length;
        logic [11:0] number;
        logic [8:0] block_left;
        logic expect_os;
    } parse_t;
    parse_t q, d;
    assign receiving_tlp=q.mode==LEGACY_TLP || q.mode==TLP_BODY;
    // Deskew retires either a data beat or an ordered-set marker.
    assign expect_os=!legacy && q.expect_os && q.mode!=DISCARD;
    wire unexpected_os=!legacy && os_boundary && !q.expect_os;
    logic [8*HIST-1:0] history;
    wire [8*(HIST+BYTES)-1:0] joined={data,history};
    wire [6:0] beat_bytes=7'(link_width*B);
    // Locate DW0 on the first beat after all four bytes have arrived.
    // Narrow links can start a TLP at any byte position.
    localparam int WINDOW=MAX_PAYLOAD==4096 ? 4 : BYTES;
    localparam int INDEX=WINDOW==1 ? 1 : $clog2(WINDOW);
    wire [12:0] after_dw0=legacy ? q.count-13'd6 : {q.length,2'b00}-q.count;
    wire [INDEX-1:0] dw0_index=INDEX'(WINDOW-1)-INDEX'(after_dw0);
    wire [8*(WINDOW+3)-1:0] dw0_window=history[8*HIST-1-:8*(WINDOW+3)];
    wire [31:0] first_dw=dw0_window[8*dw0_index+:32];
    logic [NT-1:0] done, cancelled;
    wire [NT-1:0] emit, corrupt;
    logic [(NT+1)*P-1:0] starts, ends;
    logic [(NT+1)*12-1:0] seeds;
    logic [T-1:0] tail;
    logic [NT*11-1:0] sizes;
    logic [NT*12-1:0] numbers;
    logic [ND-1:0] dl_done;
    logic [ND*P-1:0] dl_pos;
    wire [ND-1:0] dl_crc_bad;
    wire [ND*32-1:0] dl_data;
    logic malformed, ended, interrupted;
    logic [LANES-1:0] faults;

    // From x4 up, STP/SDP and the block tokens start on DW-aligned
    // lanes. At x1/x2 the first byte may be at any symbol time, so the
    // same parser takes one byte per step after a width reduction.
    localparam int NARROW=LANES==1 ? B : 2*B;
    localparam int STEPS=BYTES/4>NARROW ? BYTES/4 : NARROW;
    wire wide=LANES>=4 && link_width>=4;
    wire [31:0] stride=wide ? 4 : 1;
    wire [32*STEPS-1:0] groups=(32*STEPS)'(data);
    wire [4*STEPS-1:0] marks=(4*STEPS)'(data_k);

    // A legacy K code determines the next packet boundary. Store the
    // number of body bytes at offset zero (negative for a new packet).
    // With 128b/130b, a framing token gives the end position directly.
    // In either case payload slots need not update a running count.
    always @* begin : parse
        logic [7:0] ch, stop;
        logic [31:0] token, group;
        logic [10:0] length, finished_length;
        logic [11:0] new_number;
        logic update_number;
        logic [2:0] next_item, header_due;
        logic slot, in_body, end_header, advance, is_stp, is_sdp, by_dw;
        logic [12:0] next_limit;
        logic [3:0] keys, bad_bytes;
        logic [STEPS-1:0] available, accepted_eds;
        bit [STEPS-1:0] eds;
        bit push_dllp, push_tlp, open_tlp, end_token;
        logic [STEPS:0] invalid;
        logic [2:0] legacy_mode, block_mode;
        logic [12:0] byte_bias, before_slot, body_bytes, boundary;
        logic [8:0] block_bytes;
        logic complete, nullify, legacy_end, finish_dl, header, bad, broken_tlp, launch;
        int t, f, pos, index, last, bad_pos;
        d=q;
        done=0; cancelled=0; numbers=0; sizes=0;
        starts=0; ends=0; seeds=0;
        dl_done=0; dl_pos=0; malformed=q.mode==DISCARD; interrupted=0;
        t=0; f=0; faults=0;
        legacy_mode=q.mode; block_mode=q.mode;
        byte_bias=q.count; boundary=q.mode==TOKEN ? 0 : q.count;
        for (int i=0;i<3;i++)
            header_due[i]=q.mode==STP_HEADER && q.count[1:0]==2'(i+1);
        block_bytes=block_start ? 9'(link_width*16) : q.block_left;
        if (!legacy && block_start && q.expect_os) begin
            malformed=1; faults='1;
        end
        invalid=(STEPS+1)'(malformed);
        // Predecode which positions are free after each possible token.
        // Each step selects bits instead of comparing the previous limit.
        for (int k=0;k<STEPS;k++) begin
            available[k]=boundary<=13'((k>=NARROW || wide) ? 4*k : k);
            if (k<3 && !wide && header_due[k]) available[k]=1;
        end
        for (int j=0;j<STEPS;j++) begin
            // Slots beyond the last possible x2 symbol are DW-only.
            by_dw=j>=NARROW || wide;
            pos=by_dw ? 4*j : j;
            group=by_dw ? groups[32*j+:32] : {24'b0,data[8*j+:8]};
            keys=by_dw ? marks[4*j+:4] : {3'b0,data_k[j]};
            ch=j==0 ? data[7:0] : group[7:0];
            token=by_dw ? groups[32*j+:32] : joined[8*(HIST+j-3)+:32];
            length={token[14:8],token[7:4]};
            index=!by_dw || keys[0] ? 0 : keys[1] ? 1 : keys[2] ? 2 : 3;
            stop=group[8*index+:8];
            before_slot=byte_bias+13'(pos);
            body_bytes=before_slot+13'(index);
            // A token sets the next boundary independently of error reporting.
            // Qualify the result once at the register boundary. A gap
            // must not run through every token decision in this beat.
            slot=pos<beat_bytes;
            is_stp=ch[3:0]==4'hf;
            is_sdp=ch==SDP_TOKEN[7:0];
            // The last byte of an x1/x2 STP is three slots after its first.
            end_header=j<NARROW && &{!legacy,!wide,j<beat_bytes,header_due[0]};
            in_body=!available[j] || end_header;
            header_due={&{is_stp,available[j],!end_header},header_due[2:1]};
            advance=&{slot,!legacy,available[j],end_header || ch!=0};
            if (end_header || &{wide,ch[3:0]}) begin
                next_item=token==EDS_TOKEN ? TOKEN : TLP_BODY;
                // An STP spans four bytes. In narrow mode the parser
                // sees the completed header three bytes after its origin.
                next_limit=13'(by_dw ? 4*j : j-3)+{length,2'b0};
            end else begin
                next_item=is_sdp ? DLLP_BODY : is_stp ? STP_HEADER : EDB_BODY;
                next_limit=13'(pos+(is_sdp ? 8 : 4));
            end
            // Idle only changes availability inside the next three byte
            // slots. DW steps already reach the four-byte token boundary.
            // In byte mode also reserve the final STP byte for its length.
            if (available[j])
                for (int k=j+1;k<STEPS;k++)
                    available[k]=(k<NARROW && k<j+4 && !end_header &&
                                  (ch==0 || (k==j+3 && !wide && is_stp))) ||
                                 next_limit<=13'((k>=NARROW || wide) ? 4*k : k);
            update_number=0; new_number={token[19:16],token[31:24]};
            finished_length=legacy ? 11'((body_bytes-6)>>2) : d.length;
            // STP and EDB have different first bytes. Header detection
            // does not depend on whether a previous TLP is ending here.
            header=&{slot,!legacy,available[j],end_header || &{wide,ch[3:0]}};
            // Resolve both packet ends independently of error reporting.
            legacy_end=body_bytes>=18 && (stop==EDB || (stop==END_K && body_bytes[1:0]==2));
            complete=bit'(legacy) ? bit'(&{slot,legacy_mode==LEGACY_TLP,!bit'(keys==0),legacy_end}) :
                                    &{bit'(slot),!bit'(in_body),block_mode==TLP_BODY,13'(pos)==boundary};
            nullify=bit'(legacy) ? stop==EDB : ch==8'hc0;
            launch=0; finish_dl=0; bad=0; broken_tlp=0;
            last=pos; bad_pos=pos; bad_bytes=0;
            if (slot) begin
                if (legacy) begin
                    case (legacy_mode)
                        TOKEN: if (keys[0] && (ch==STP || ch==SDP)) begin
                            if (|keys[3:1]) begin
                                bad=1; broken_tlp=ch==STP;
                                bad_pos=pos+(keys[1] ? 1 : keys[2] ? 2 : 3);
                            end
                            if (ch==STP) begin
                                launch=1;
                                update_number=wide;
                                new_number={group[11:8],group[23:16]};
                            end
                        end else for (int k=3;k>=0;k--)
                            if (keys[k] && group[8*k+:8]!=PAD) begin
                                bad=1; bad_pos=pos+k;
                            end
                        LEGACY_TLP: if (keys==0) begin
                            update_number=!wide && before_slot==1;
                            new_number={joined[8*(HIST+j-1)+:4],ch};
                            if (&(before_slot+13'(stride))) begin bad=1; broken_tlp=1; end
                        end else begin
                            last=pos+index; bad_pos=last;
                            if (legacy_end) begin
                                for (int k=3;k>0;k--) if (k>index && keys[k] && group[8*k+:8]!=PAD) begin
                                    bad=1; bad_pos=pos+k;
                                end
                            end else begin bad=1; broken_tlp=1; end
                        end
                        DLLP_BODY: begin
                            finish_dl=body_bytes==6 && stop==END_K && keys[index];
                            if (!finish_dl && (keys!=0 || before_slot+13'(stride)>6)) begin
                                bad=1; bad_pos=pos+index;
                            end
                        end
                        default: bad=1;
                    endcase
                end else if (in_body) begin
                    // A partial STP, SDP or EDB can span beats at x1/x2.
                    if (block_mode==DLLP_BODY)
                        finish_dl=13'(pos+stride)==boundary;
                    bad=bit'(&{block_mode==DLLP_BODY,13'(pos+7)==boundary,ch!=SDP_TOKEN[15:8]} ||
                             (block_mode==EDB_BODY && ch!=8'hc0));
                end else begin
                    if (&{block_mode==TLP_BODY,13'(pos)==boundary,ch==8'hc0}) begin
                        for (int k=1;k<4;k++) bad_bytes[k]=wide && group[8*k+:8]!=8'hc0;
                        bad=|bad_bytes;
                    end else if (link_width==2 && pos[0]) begin
                        if (ch!=0) bad=1;
                    end else if (is_sdp) begin
                        if (wide && group[15:8]!=SDP_TOKEN[15:8]) begin
                            bad=1; bad_pos=pos+1;
                        end
                    end else if (ch!=0) bad=!bit'(is_stp);
                    else begin
                        for (int k=1;k<4;k++) bad_bytes[k]=group[8*k+:8]!=0;
                        bad=|bad_bytes;
                    end
                end
            end
            // Classify EDS without waiting for the preceding packet to end.
            end_token=token==EDS_TOKEN && block_bytes==9'(pos+stride);
            eds[j]=header && end_token;
            accepted_eds[j]=eds[j] && !malformed;
            if (header && !end_token && (length<5 || length>=1152 || token!=stp_token(length,new_number))) begin
                bad=1; bad_pos=pos+stride-1;
            end
            if (header && !end_token) begin
                launch=1; update_number=1;
            end
            if (!malformed && bad) begin
                // Report every affected Lane of this token (4.2.2.3.3).
                faults=LANES'(|bad_bytes ? bad_bytes : 4'd1) << (bad_pos & (int'(link_width)-1));
                // PIPE reported this lane when the bad symbol arrived.
                // Preserve a Lane Status clear during deskew.
                if (legacy && keys[bad_pos-pos] && group[8*(bad_pos-pos)+:8]==RX_ERROR_K)
                    faults=0;
                interrupted=broken_tlp;
            end
            if (legacy && slot && |keys) begin
                legacy_mode=keys[0] && ch==STP ? LEGACY_TLP : keys[0] && ch==SDP ? DLLP_BODY : TOKEN;
                byte_bias=-13'(pos+1);
            end
            // Stop committing at the first fault. A TLP ending at
            // the faulty token still precedes it on the wire.
            // Each committed record owns its slot. Keep the enables
            // two-state like procedural if, then OR the disjoint fields.
            push_dllp=!malformed && finish_dl;
            push_tlp=~|{invalid,!complete};
            open_tlp=~|{invalid,!launch};
            dl_done|=ND'(push_dllp)<<f;
            dl_pos|=(push_dllp ? (ND*P)'(pos+stride-int'(legacy)) : 0) << (P*f);
            done|=NT'(push_tlp)<<t;
            cancelled|=NT'(push_tlp && nullify)<<t;
            ends|=(push_tlp ? ((NT+1)*P)'(last) : 0) << (P*t);
            sizes|=(push_tlp ? (NT*11)'(finished_length) : 0) << (11*t);
            numbers|=(push_tlp ? (NT*12)'(d.number) : 0) << (12*t);
            // Count candidates separately from the fault mask. After the
            // first fault no later slot commits and the tail is discarded.
            f=f+int'(finish_dl);
            t=t+int'(complete);
            starts|=open_tlp ? ((NT+1)*P)'(pos+(legacy ? 1 : stride)) << (P*t) : '0;
            seeds|=open_tlp ? ((NT+1)*12)'(new_number) << (12*t) : '0;
            invalid[j+1]=bad;
            malformed=|invalid;
            if (update_number) d.number=new_number;
            if (advance) begin
                block_mode=next_item; boundary=next_limit;
                if (next_item==TLP_BODY) d.length=length-2;
            end
        end
        for (int i=0;i<NT;i++) if (!done[i]) ends[P*i+:P]=P'(beat_bytes);
        ends[P*NT+:P]=P'(beat_bytes);
        d.expect_os=q.expect_os || |eds;
        ended=|accepted_eds;
        tail=malformed ? 0 : T'(t);
        if (legacy) begin
            d.mode=legacy_mode;
            d.count=byte_bias+13'(beat_bytes);
            if (PIPE_WIDTH>8 && MAX_PAYLOAD==4096 && link_width==1 && after_dw0<13'(B))
                d.length=pcie_tlp_pkg::packet_dw(first_dw);
        end else begin
            d.block_left=block_bytes-9'(beat_bytes);
            d.mode=boundary>13'(beat_bytes) || (boundary==13'(beat_bytes) && block_mode==TLP_BODY) ? block_mode : TOKEN;
            d.count=boundary-13'(beat_bytes);
        end
        if (malformed) d.mode=DISCARD;
    end

    // On x1 reserve the four symbols leading up to the END beat.
    // END is 4*length+6-count bytes ahead. Only the arbiter uses
    // this prediction. K.END and LCRC still govern delivery.
    wire [12:0] before_end=q.count+13'(B)-13'd3;
    assign near_end=PIPE_WIDTH>8 && MAX_PAYLOAD==4096 && link_width==1 &&
                    valid && !clear && q.mode==LEGACY_TLP && q.count>=11 &&
                    before_end[12:2]==q.length;

    // A DLLP's six bytes end at the current byte (128b/130b) or
    // immediately before END (8b/10b). Use the last six bytes of history.
    wire [8*(BYTES+6)-1:0] dl_window=joined[8*(HIST-6)+:8*(BYTES+6)];
    for (genvar i=0;i<ND;i++) begin : control_crc
        wire [47:0] frame=dl_window[8*dl_pos[P*i+:P]+:48];
        wire [15:0] check;
        pcie_crc #(.WIDTH(16),.SEED_ONES(1)) crc16(.data(frame[31:0]),.value(check));
        assign dl_data[32*i+:32]=frame[31:0];
        assign dl_crc_bad[i]=check!=~frame[47:32];
    end
    wire [ND-1:0] dl_emit=dl_done & ~dl_crc_bad;
    wire dl_error=|(dl_done & dl_crc_bad);

    // Each completed TLP and the possible open tail have independent
    // spans [first,last). The previous beat contributes to span 0 only.
    // Align the end of the span with the end of the CRC matrix. For a
    // span shorter than four bytes the unconsumed seed bits pass through.
    wire [31:0] residue [0:NT];
    logic [31:0] carry;
    for (genvar i=0;i<=NT;i++) begin : packet_crc
        wire [P-1:0] first=starts[P*i+:P];
        wire [P-1:0] last=ends[P*i+:P];
        wire [P-1:0] pad=P'(BYTES)-last;
        wire [11:0] number=seeds[12*i+:12];
        wire [31:0] prefix;
        pcie_crc #(.BITS(16),.SEED_ONES(1)) sequence_crc(
            .data({number[7:0],4'b0,number[11:8]}),.value(prefix));
        wire [31:0] seed=first==0 ? carry : legacy ? '1 : prefix;
        wire [8*BYTES-1:0] body;
        for (genvar j=0;j<BYTES;j++)
            assign body[8*j+:8]=first<=j ? data[8*j+:8] : 0;
        wire [8*BYTES+31:0] state={{(8*BYTES){1'b0}},seed} << {(pad+first),3'b0};
        wire [8*BYTES-1:0] input_bits=(body << {pad,3'b0}) ^ state[8*BYTES-1:0];
        wire [31:0] folded;
        pcie_crc #(.BITS(8*BYTES)) crc32(.data(input_bits),.value(folded));
        assign residue[i]=folded ^ state[8*BYTES+:32];
        if (i<NT) begin
            wire deliver=!cancelled[i] || residue[i]!=0;
            assign emit[i]=done[i] && deliver;
            assign corrupt[i]=&{done[i],deliver,cancelled[i] || residue[i]!=32'hdebb20e3};
        end
    end
    always_ff @(posedge clk)
        if (valid) carry<=residue[tail];

    always_ff @(posedge clk)
        if (valid) history<=joined[8*beat_bytes+:8*HIST];
    // A frame longer than a queue slot loses its head from history.
    // Only slot zero can span more than a beat.
    wire [31:0] long_dw0;
    if (MAX_PAYLOAD<4096) begin : keep_header
        logic [31:0] saved;
        always_ff @(posedge clk)
            if (valid && receiving_tlp && after_dw0<13'(beat_bytes))
                saved<=first_dw;
        assign long_dw0=saved;
    end else assign long_dw0=0;
    for (genvar i=0;i<NT;i++) begin : extract
        // Every later slot began after a packet ended on this beat.
        // Mask before zero extension so these slots need no history shifter.
        localparam int PAST=i==0 ? HIST : 0, A=$clog2(PAST+BYTES);
        localparam int W=i==0 ? TLP_W : 8*BYTES;
        wire [10:0] size=sizes[11*i+:11];
        wire [A-1:0] origin=A'(PAST+ends[i*P+:P]-4-size*4);
        wire [8*(PAST+BYTES)-1:0] source=joined[8*(HIST-PAST)+:8*(PAST+BYTES)];
        wire [W-1:0] payload=W'(source >> {origin,3'b0});
        wire [W-1:0] packet=payload & ({W{1'b1}}>>(W-32*size));
        always_ff @(posedge clk)
            if (emit[i] && valid)
                tlp[TLP_W*i+:TLP_W]<=i==0 && size>11'(TLP_W/32) ? TLP_W'(long_dw0) : TLP_W'(packet);
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            q<='0; tlp_valid<=0; bad_tlp<=0; dllp_valid<=0;
            bad_dllp<=0; framing_error<=0; stream_end<=0;
            framing_lane<=0; interrupted_tlp<=0;
        end else begin
            if (clear) q<='0;
            else if (valid) q<=d;
            else if (!legacy && os_boundary) begin
                q.expect_os<=0;
                if (unexpected_os) q.mode<=DISCARD;
            end
            tlp_valid<=valid && !clear ? emit : 0;
            bad_tlp<=valid && !clear ? corrupt : 0;
            dllp_valid<=valid && !clear ? dl_emit : 0;
            bad_dllp<=valid && !clear && dl_error;
            framing_error<=!clear && q.mode!=DISCARD && (unexpected_os || (valid && malformed));
            framing_lane<=valid && !clear && q.mode!=DISCARD ? faults : 0;
            interrupted_tlp<=!clear && ((valid && interrupted) || (unexpected_os && receiving_tlp));
            stream_end<=valid && !clear && ended;
        end
    end
    always_ff @(posedge clk) if (valid) begin
        dwords<=sizes; seq<=numbers; dllp<=dl_data;
    end
endmodule
