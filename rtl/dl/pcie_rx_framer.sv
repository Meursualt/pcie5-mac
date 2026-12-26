// Parallel byte walker. History is shifted once per beat, then each end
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
        logic [23:0] token;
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

    always @* begin : parse
        logic [7:0] ch;
        logic [31:0] token;
        logic [10:0] length;
        logic k, complete, nullify, finish_dl;
        logic [1:0] idle_pad;
        int t, f;
        d=q;
        origin=0; done=0; cancelled=0; numbers=0; sizes=0;
        starts=0; ends={(NT+1){beat_bytes[P-1:0]}}; seeds=0;
        dl_done=0; dl_pos=0; malformed=0; ended=0; interrupted=0;
        t=0; f=0; ch=0; token=0; length=0; k=0; idle_pad=0; faults=0;
        complete=0; nullify=0; finish_dl=0;
        if (!legacy && os_boundary) begin
            if (!q.expect_os) malformed=1;
            d.expect_os=0;
        end else if (!legacy && block_start && valid) begin
            if (q.expect_os) begin malformed=1; faults='1; end
            d.block_left=link_width*16;
        end
        for (int i=0;i<BYTES;i++) begin
            if (valid && i<beat_bytes && !malformed && d.mode!=DISCARD) begin
                ch=data[8*i+:8];
                k=legacy && data_k[i];
                complete=0; nullify=0; finish_dl=0;
                // The first byte after a Gen3+ TLP may also begin the next
                // token. EDB is the only token that nullifies the prior TLP.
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
                            if (k && ch==STP) begin
                                starts[P*t+:P]=P'(i+1);
                                d.mode=LEGACY_TLP;
                            end else if (k && ch==SDP) d.mode=DLLP_BODY;
                            else if (k && ch!=PAD) malformed=1;
                        end else if (idle_pad!=0) begin
                            if (ch!=0) malformed=1;
                            idle_pad=idle_pad-1'b1;
                        end else if (ch[3:0]==4'hf) begin
                            d.token[7:0]=ch;
                            d.count=1;
                            d.mode=STP_HEADER;
                        end else if (ch==SDP_TOKEN[7:0]) d.mode=SDP_HEADER;
                        else if (ch!=0) malformed=1;
                        else idle_pad=link_width>=4 ? 3 : link_width==2 ? 1 : 0;
                    end
                    LEGACY_TLP: begin
                        if (!k) begin
                            if (d.count==0) d.number[11:8]=ch[3:0];
                            if (d.count==1) d.number[7:0]=ch;
                            d.count=d.count+1'b1;
                            if (&d.count) malformed=1;
                        end else if (d.count>=18 && (ch==EDB || (ch==END_K && d.count[1:0]==2))) begin
                            d.length=11'((d.count-6)>>2);
                            complete=1;
                            nullify=ch==EDB;
                            d.mode=TOKEN;
                        end else malformed=1;
                    end
                    STP_HEADER: begin
                        if (d.count==1) d.token[15:8]=ch;
                        if (d.count==2) d.token[23:16]=ch;
                        if (d.count==3) begin
                            token={ch,d.token};
                            length={d.token[14:8],d.token[7:4]};
                            d.number={d.token[19:16],ch};
                            if (token==EDS_TOKEN && d.block_left==1) begin
                                d.mode=TOKEN; d.expect_os=1; ended=1;
                            end else if (length<5 || length>=1152 ||
                                         token!=stp_token(length,d.number)) malformed=1;
                            else begin
                                starts[P*t+:P]=P'(i+1);
                                seeds[12*t+:12]=d.number;
                                d.count=(13'(length)-1'b1)<<2;
                                d.length=length-2;
                                d.mode=TLP_BODY;
                            end
                        end else d.count=d.count+1'b1;
                    end
                    TLP_BODY: begin
                        d.count=d.count-1'b1;
                        if (d.count==0) d.mode=CHECK_END;
                    end
                    EDB_BODY: begin
                        if (ch!=8'hc0) malformed=1;
                        d.count=d.count-1'b1;
                        if (d.count==0) d.mode=TOKEN;
                    end
                    SDP_HEADER: begin
                        if (ch!=SDP_TOKEN[15:8]) malformed=1;
                        d.mode=DLLP_BODY;
                        d.count=0;
                    end
                    DLLP_BODY: begin
                        if (k) malformed=1;
                        d.count=d.count+1'b1;
                        if (d.count==6) begin
                            d.mode=legacy ? DLLP_END : TOKEN;
                            finish_dl=!legacy;
                        end
                    end
                    DLLP_END: begin
                        if (!k || ch!=END_K) malformed=1;
                        else finish_dl=1;
                        d.mode=TOKEN;
                    end
                    default: malformed=1;
                endcase
                if (finish_dl) begin
                    dl_done[f]=1;
                    dl_pos[P*f+:P]=P'(i)+P'(!legacy);
                    f=f+1;
                end
                if (complete) begin
                    done[t]=1;
                    cancelled[t]=nullify;
                    ends[P*t+:P]=P'(i);
                    sizes[11*t+:11]=d.length;
                    numbers[12*t+:12]=d.number;
                    // Long packets keep their true length for rejection
                    // after link integrity and sequence checks.
                    if (d.length<=11'(TLP_W/32)) origin[A*t+:A]=A'(HIST+i-4-d.length*4);
                    t=t+1;
                end
                if (malformed) faults[i & (int'(link_width)-1)]=1;
                if (!legacy) d.block_left=d.block_left-1'b1;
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
        pcie_crc #(.WIDTH(16)) crc16(.data(frame[31:0]^32'hffff),.value(check));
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
        wire [31:0] seed=first==0 ? carry : legacy ? '1 : seq_crc(seeds[12*i+:12]);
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
