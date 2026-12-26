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
    output logic bad_dllp, framing_error, stream_end, receiving_tlp, interrupted_tlp,
    output logic [LANES-1:0] framing_lane
);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    localparam int B=PIPE_WIDTH/8, HIST=TLP_W/8+8;
    localparam int A=$clog2(HIST+BYTES), P=$clog2(BYTES+1), T=$clog2(NT+1);
    localparam logic [3:0] TOKEN=0, LEGACY_TLP=1, DLLP_BODY=2, DLLP_END=3,
        STP_HEADER=4, SDP_HEADER=5, TLP_BODY=6, CHECK_END=7, EDB_BODY=8, DISCARD=9;
    typedef struct packed {
        logic [3:0] mode;
        logic [12:0] count;
        logic [10:0] length;
        logic [11:0] number;
        logic [8:0] block_left;
        logic expect_os;
    } parse_t;
    parse_t q, d;
    assign receiving_tlp=q.mode==LEGACY_TLP || q.mode==TLP_BODY || q.mode==CHECK_END;
    logic [8*HIST-1:0] history;
    wire [8*(HIST+BYTES)-1:0] joined={data,history};
    wire [6:0] beat_bytes=7'(link_width*B);
    logic [NT*A-1:0] origin;
    logic [NT-1:0] done, cancelled;
    wire [NT-1:0] emit, corrupt;
    logic [(NT+1)*P-1:0] starts, ends;
    logic [(NT+1)*12-1:0] seeds;
    logic [T-1:0] tail;
    logic [NT*11-1:0] sizes;
    logic [NT*12-1:0] numbers;
    logic [ND-1:0] dl_done;
    logic [ND*P-1:0] dl_pos;
    wire [ND-1:0] dl_emit;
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

    always @* begin : parse
        logic [7:0] ch, stop;
        logic [31:0] token, group;
        logic [10:0] length;
        logic [3:0] keys;
        logic complete, nullify, finish_dl, header;
        logic idle_pad;
        int t, f, pos, index, last, bad_pos;
        d=q;
        origin=0; done=0; cancelled=0; numbers=0; sizes=0;
        starts=0; ends={(NT+1){beat_bytes[P-1:0]}}; seeds=0;
        dl_done=0; dl_pos=0; malformed=0; ended=0; interrupted=0;
        t=0; f=0; idle_pad=0; faults=0;
        if (!legacy && os_boundary) begin
            if (!q.expect_os) malformed=1;
            d.expect_os=0;
        end else if (!legacy && block_start && valid) begin
            if (q.expect_os) begin malformed=1; faults='1; end
            d.block_left=link_width*16;
        end
        for (int j=0;j<STEPS;j++) begin
            pos=wide ? 4*j : j;
            group=wide ? groups[32*j+:32] : {24'b0,data[8*j+:8]};
            keys=wide ? marks[4*j+:4] : {3'b0,data_k[j]};
            ch=group[7:0];
            token=wide ? group : joined[8*(HIST+j-3)+:32];
            length={token[14:8],token[7:4]};
            index=keys[0] ? 0 : keys[1] ? 1 : keys[2] ? 2 : 3;
            stop=group[8*index+:8];
            complete=0; nullify=0; finish_dl=0; header=0;
            last=pos; bad_pos=pos;
            if (valid && pos<beat_bytes && !malformed && d.mode!=DISCARD) begin
                // The symbol that decides whether a TLP was nullified can
                // also be the start of the next packet.
                if (d.mode==CHECK_END) begin
                    complete=1;
                    nullify=ch==8'hc0;
                    d.mode=nullify ? EDB_BODY : TOKEN;
                    d.count=4;
                end
                case (d.mode)
                    TOKEN: begin
                        d.count=0;
                        if (legacy) begin
                            if (keys[0] && (ch==STP || ch==SDP)) begin
                                if (|keys[3:1]) begin
                                    malformed=1;
                                    bad_pos=pos+(keys[1] ? 1 : keys[2] ? 2 : 3);
                                end
                                d.count=wide ? 3 : 0;
                                if (ch==STP) begin
                                    starts[P*t+:P]=P'(pos+1);
                                    if (wide) d.number={group[11:8],group[23:16]};
                                    d.mode=LEGACY_TLP;
                                end else d.mode=DLLP_BODY;
                            end else begin
                                for (int k=3;k>=0;k--)
                                    if (keys[k] && group[8*k+:8]!=PAD) begin
                                        malformed=1;
                                        bad_pos=pos+k;
                                    end
                            end
                        end else if (idle_pad) begin
                            if (ch!=0) malformed=1;
                            idle_pad=0;
                        end else if (ch[3:0]==4'hf) begin
                            if (wide) header=1;
                            else begin d.count=1; d.mode=STP_HEADER; end
                        end else if (ch==SDP_TOKEN[7:0]) begin
                            if (!wide) d.mode=SDP_HEADER;
                            else if (group[15:8]!=SDP_TOKEN[15:8]) begin
                                malformed=1; bad_pos=pos+1;
                            end else begin d.mode=DLLP_BODY; d.count=2; end
                        end else if (ch!=0) malformed=1;
                        else if (!wide) idle_pad=link_width==2;
                        else for (int k=3;k>=1;k--) if (group[8*k+:8]!=0) begin
                            malformed=1; bad_pos=pos+k;
                        end
                    end
                    LEGACY_TLP: begin
                        if (keys==0) begin
                            if (d.count==0) d.number[11:8]=ch[3:0];
                            if (d.count==1) d.number[7:0]=ch;
                            d.count=d.count+13'(stride);
                            if (&d.count) malformed=1;
                        end else begin
                            last=pos+index;
                            bad_pos=last;
                            d.count=d.count+13'(index);
                            if (d.count>=18 && (stop==EDB || (stop==END_K && d.count[1:0]==2))) begin
                                d.length=11'((d.count-6)>>2);
                                complete=1;
                                nullify=stop==EDB;
                                d.mode=TOKEN;
                                // A cut-through EDB may end before the last
                                // byte of the DW. Only PAD may follow as K.
                                for (int k=3;k>0;k--) if (k>index && keys[k] &&
                                        group[8*k+:8]!=PAD) begin
                                    malformed=1; bad_pos=pos+k;
                                end
                            end else malformed=1;
                        end
                    end
                    STP_HEADER: begin
                        if (d.count==3) header=1;
                        else d.count=d.count+1'b1;
                    end
                    TLP_BODY: begin
                        d.count=d.count-13'(stride);
                        if (d.count==0) d.mode=CHECK_END;
                    end
                    EDB_BODY: begin
                        for (int k=3;k>=0;k--) if (k<stride && group[8*k+:8]!=8'hc0) begin
                            malformed=1; bad_pos=pos+k;
                        end
                        d.count=d.count-13'(stride);
                        if (d.count==0) d.mode=TOKEN;
                    end
                    SDP_HEADER: begin
                        if (ch!=SDP_TOKEN[15:8]) malformed=1;
                        d.mode=DLLP_BODY;
                        d.count=0;
                    end
                    DLLP_BODY: begin
                        if (wide) begin
                            finish_dl=!legacy || (keys==8 && group[31:24]==END_K);
                            if (!finish_dl) begin malformed=1; bad_pos=pos+index; end
                            d.mode=TOKEN;
                        end else begin
                            if (legacy && keys[0]) malformed=1;
                            d.count=d.count+1'b1;
                            if (d.count==6) begin
                                d.mode=legacy ? DLLP_END : TOKEN;
                                finish_dl=!legacy;
                            end
                        end
                    end
                    DLLP_END: begin
                        if (!keys[0] || ch!=END_K) malformed=1;
                        else finish_dl=1;
                        d.mode=TOKEN;
                    end
                    default: malformed=1;
                endcase
                if (finish_dl) begin
                    dl_done[f]=1;
                    dl_pos[P*f+:P]=P'(pos+stride)-P'(legacy);
                    f=f+1;
                end
                if (complete) begin
                    done[t]=1;
                    cancelled[t]=nullify;
                    ends[P*t+:P]=P'(last);
                    sizes[11*t+:11]=d.length;
                    numbers[12*t+:12]=d.number;
                    if (d.length<=11'(TLP_W/32)) origin[A*t+:A]=A'(HIST+last-4-d.length*4);
                    t=t+1;
                end
                // Commit the next STP only after capturing the previous
                // length and sequence, even if both share this DW.
                if (header) begin
                    d.number={token[19:16],token[31:24]};
                    if (token==EDS_TOKEN && d.block_left==9'(stride)) begin
                        d.mode=TOKEN; d.expect_os=1; ended=1;
                    end else if (length<5 || length>=1152 || token!=stp_token(length,d.number)) begin
                        malformed=1; bad_pos=pos+stride-1;
                    end else begin
                        starts[P*t+:P]=P'(pos+stride);
                        seeds[12*t+:12]=d.number;
                        d.count=(13'(length)-1'b1)<<2;
                        d.length=length-2;
                        d.mode=TLP_BODY;
                    end
                end
                if (malformed) faults[bad_pos & (int'(link_width)-1)]=1;
                if (!legacy) d.block_left=d.block_left-9'(stride);
            end
        end
        tail=T'(t);
        if (malformed) begin
            interrupted=d.mode==LEGACY_TLP;
            d.mode=DISCARD;
        end
    end

    // A DLLP's six bytes end at the current byte (128b/130b) or
    // immediately before END (8b/10b). Use the last six bytes of history.
    wire [8*(BYTES+6)-1:0] dl_window=joined[8*(HIST-6)+:8*(BYTES+6)];
    for (genvar i=0;i<ND;i++) begin : control_crc
        wire [47:0] frame=dl_window[8*dl_pos[P*i+:P]+:48];
        wire [15:0] check;
        pcie_crc #(.WIDTH(16),.SEED_ONES(1)) crc16(.data(frame[31:0]),.value(check));
        assign dl_data[32*i+:32]=frame[31:0];
        assign dl_emit[i]=dl_done[i] && ~check==frame[47:32];
    end
    wire dl_error=|(dl_done & ~dl_emit);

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
            assign emit[i]=done[i] && (!cancelled[i] || residue[i]!=0);
            assign corrupt[i]=emit[i] && (cancelled[i] || residue[i]!=32'hdebb20e3);
        end
    end
    always_ff @(posedge clk)
        if (valid) carry<=residue[tail];

    always_ff @(posedge clk)
        if (valid) history<=joined[8*beat_bytes+:8*HIST];
    for (genvar i=0;i<NT;i++) begin : extract
        wire [TLP_W-1:0] payload=joined[8*origin[i*A+:A]+:TLP_W];
        always_ff @(posedge clk)
            if (emit[i] && valid)
                tlp[TLP_W*i+:TLP_W]<=sizes[11*i+:11]>11'(TLP_W/32) ? '0 :
                    payload & ({TLP_W{1'b1}}>>(TLP_W-32*sizes[11*i+:11]));
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            q<='0; tlp_valid<=0; bad_tlp<=0; dllp_valid<=0;
            bad_dllp<=0; framing_error<=0; stream_end<=0;
            framing_lane<=0; interrupted_tlp<=0;
        end else begin
            if (clear) q<='0;
            else if (valid || os_boundary) q<=d;
            tlp_valid<=valid && !clear ? emit : 0;
            bad_tlp<=valid && !clear ? corrupt : 0;
            dllp_valid<=valid && !clear ? dl_emit : 0;
            bad_dllp<=valid && !clear && dl_error;
            framing_error<=(valid || os_boundary) && !clear && malformed && q.mode!=DISCARD;
            framing_lane<=valid && !clear && q.mode!=DISCARD ? faults : 0;
            interrupted_tlp<=valid && !clear && interrupted;
            stream_end<=valid && !clear && ended;
        end
    end
    always_ff @(posedge clk) begin
        dwords<=sizes; seq<=numbers; dllp<=dl_data;
    end
endmodule
