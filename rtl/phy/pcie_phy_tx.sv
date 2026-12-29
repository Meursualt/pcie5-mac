// Orders complete sets, then serializes one symbol group per PIPE step.
// In L0 the framer finishes its packet and terminates the data stream
// before granting a scheduled SKP or a transition to Recovery.
module pcie_phy_tx #(
    parameter int LANES=4, PIPE_WIDTH=32
) (
    input  logic clk, rst_n, step,
    input  logic [5:0] state,
    input  logic [2:0] gen,
    input  logic [LANES-1:0] idle,
    input  logic [3:0] request,
    input  logic force_exit, reset_interval, in_stream, stop_stream, stream_paused,
    input  logic [7:0] link_id, n_fts, rates, control,
    input  logic [LANES-1:0] pad_link, pad_lane,
    input  logic [LANES*8-1:0] lane_id,
    input  logic [LANES*31-1:0] eq,
    input  logic [LANES*15-1:0] margin,
    input  logic [LANES*4-1:0] test_preset,
    input  logic [LANES*8-1:0] pattern_status,
    input  logic [LANES-1:0] jitter,
    input  logic [LANES-1:0] loop_noise,
    input  logic modified, sos,
    output logic [LANES-1:0] tx_compliance,
    input  logic [LANES*3-1:0] seed_index,
    input  logic disable_scramble, precode,
    input  logic [LANES*PIPE_WIDTH-1:0] stream_data,
    input  logic [LANES*PIPE_WIDTH/8-1:0] stream_k,
    output logic stream_step, stream_last, pause_req,
    output logic [3:0] block_offset,
    output logic finished,
    output logic [3:0] sent,
    output logic [LANES*PIPE_WIDTH-1:0] tx_data,
    output logic [LANES*PIPE_WIDTH/8-1:0] tx_k,
    output logic [LANES*2-1:0] tx_header
);
    import pcie_pkg::*;
    localparam int B=PIPE_WIDTH/8;
    wire legacy=gen<3;
    logic [3:0] offset, current;
    logic [5:0] ts_count;
    logic [16:0] since_exit;
    logic [12:0] symbols;
    logic [2:0] pending_skips;
    logic second_exit, next_control, after_data, grant_skip;
    wire training=request==OS_TS1 || request==OS_TS2;
    // Base 5.0 section 4.2.4.3. A peer can postpone the regular
    // interval during equalization, but not the 65536-TS1 limit.
    wire periodic=!legacy || state==CFG_WIDTH_START || state==RC_LOCK || state==RC_CONFIG;
    wire need_exit=second_exit || (gen>1 && training && (force_exit || since_exit[16] ||
                   (periodic && ts_count>=32 && !reset_interval)));
    // Once EDS has committed a block to a SKP, a coincident stop must
    // let the SKP pass before asking for the final EDS of the stream.
    wire skip_due=|pending_skips && (!stop_stream || (!legacy && grant_skip));
    wire first=offset==0;
    wire [12:0] interval=legacy ? 13'd1280 : 13'd5952; // 372 blocks
    wire schedule=step && symbols==interval-13'(B);
    // Service an interval ending on the last TS2 before the stream starts.
    // Keep Control SKP and SDS adjacent at Gen4+ (4.2.6.4.5, 4.2.7.3).
    wire preamble_start=request==OS_CTL || (gen==3 && request==OS_SDS);
    wire send_skip=skip_due && (training || preamble_start || (in_stream && grant_skip));
    wire [3:0] selected=need_exit ? OS_EIEOS :
        send_skip ? (gen>=4 && in_stream && next_control ? OS_CTL : OS_SKP) : request;
    wire short_set=legacy && (sent==OS_EIOS || sent==OS_FTS || sent==OS_SKP);
    wire [LANES-1:0] pattern_end;
    wire pattern_mode=sent==OS_PATTERN;
    wire last_word=pattern_mode ? pattern_end[0] : legacy && sent==OS_DATA ? 1'b1 :
                   short_set ? offset==4'(4-B) : offset==4'(16-B);
    wire take_skip=step && first && send_skip && !need_exit;
    assign sent=first ? selected : current;
    assign block_offset=offset;
    assign finished=step && last_word;
    assign stream_step=step && sent==OS_DATA;
    assign stream_last=last_word;
    assign pause_req=in_stream && (skip_due || stop_stream);

    // The framer acknowledges on its last data beat. Select the ordered
    // set on the *next* beat, even when PIPE inserts a header gap.
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) grant_skip<=0;
        else if (!in_stream) grant_skip<=0;
        // A long 8b/10b packet can owe several consecutive SKPs.
        // A 128b/130b stream must insert a Data Block with EDS between them.
        else if (take_skip) grant_skip<=legacy;
        // Use a coincident 8b/10b boundary. An extra Idle beat can
        // exceed the PM_Enter_L1 gap after an Ack (5.3.2.1).
        else if (stream_step && last_word) grant_skip<=stream_paused && (skip_due || (legacy && schedule));

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            offset<=0; current<=0; ts_count<=0; symbols<=0; since_exit<=0;
            pending_skips<=0; second_exit<=0; next_control<=0; after_data<=0;
        end else if (&idle) begin
            offset<=0; ts_count<=0; symbols<=0; pending_skips<=0; since_exit<=0;
            second_exit<=0; next_control<=0; after_data<=0;
        end else begin
            if (step) begin
                offset<=last_word ? 0 : offset+4'(B);
                if (first) current<=sent;
                symbols<=schedule ? 0 : symbols+13'(B);
                case ({schedule,take_skip})
                    2'b10: if (pending_skips!=7) pending_skips<=pending_skips+1'b1;
                    2'b01: pending_skips<=pending_skips-1'b1;
                    default: ;
                endcase
            end
            if (finished) begin
                after_data<=sent==OS_DATA;
                if (periodic && (sent==OS_TS1 || sent==OS_TS2)) ts_count<=ts_count+1'b1;
                if (!legacy && sent==OS_TS1) since_exit<=since_exit+1'b1;
                if (sent==OS_EIEOS) begin
                    ts_count<=0; since_exit<=0;
                    second_exit<=gen==5 && !second_exit;
                end
                if (sent==OS_CTL || sent==OS_SDS) next_control<=0;
                else if (sent==OS_SKP && gen>=4 && in_stream) next_control<=1;
            end
            if (reset_interval) ts_count<=0;
        end
    end

    for (genvar i=0;i<LANES;i++) begin : lane
        wire [127:0] os;
        wire [15:0] k;
        wire [22:0] lfsr;
        wire parity;
        logic [127:0] saved;
        logic [15:0] saved_k;
        pcie_os_tx generator(.gen, .kind(sent), .link_id, .lane_id(lane_id[8*i+:8]),
            .n_fts, .rates, .control, .eq(eq[31*i+:31]), .pad_link(pad_link[i]),
            .pad_lane(pad_lane[i]), .lfsr, .parity, .after_data, .margin(margin[15*i+:15]),
            .symbols(os), .data_k(k));
        always_ff @(posedge clk)
            if (step && first && sent!=OS_DATA) begin saved<=os; saved_k<=k; end
        wire [PIPE_WIDTH-1:0] pattern_data;
        wire [B-1:0] pattern_k;
        wire [1:0] pattern_header;
        wire use_pattern=pattern_mode || loop_noise[i];
        wire negative;
        assign tx_compliance[i]=!idle[i] && negative;
        pcie_pattern #(.PIPE_WIDTH(PIPE_WIDTH)) test_data(
            .clk,.rst_n,.enable(use_pattern),.step(step && (!idle[i] || pattern_mode)),
            .modified(modified || loop_noise[i]),.jitter(jitter[i] && !loop_noise[i]),
            .sos,.gen,.lane(seed_index[3*i+:3]),.preset(test_preset[4*i+:4]),
            .error_status(pattern_status[8*i+:8]),.data(pattern_data),.data_k(pattern_k),
            .header(pattern_header),.negative,.boundary(pattern_end[i]));
        // A frame carries STP, SDP, END, EDB and PAD. Only the
        // pattern and OS generators can issue a scrambler command.
        wire stream=sent==OS_DATA && !use_pattern;
        wire [PIPE_WIDTH-1:0] special=use_pattern ? pattern_data :
            first ? os[PIPE_WIDTH-1:0] : saved[8*offset+:PIPE_WIDTH];
        wire [B-1:0] special_k=use_pattern ? pattern_k : first ? k[B-1:0] : saved_k[offset+:B];
        wire [PIPE_WIDTH-1:0] raw=stream ? stream_data[PIPE_WIDTH*i+:PIPE_WIDTH] : special;
        wire [B-1:0] codes=stream ? stream_k[B*i+:B] : special_k;
        wire [1:0] hdr=use_pattern ? pattern_header : sent==OS_DATA ? HDR_DATA : HDR_OS;
        assign tx_k[B*i+:B]=legacy ? codes : '0;
        assign tx_header[2*i+:2]=!legacy && first ? hdr : 0;
        wire parity_end=finished && !idle[i] && (sent==OS_CTL || (gen==3 && sent==OS_SKP));
        pcie_lane_codec #(.PIPE_WIDTH(PIPE_WIDTH)) codec(
            .shortened('0),.skp_check({parity_end,3'b0}),
            .clear_parity(state==RC_SPEED || state==DET_QUIET),
            .clk, .rst_n, .idle(idle[i]), .step, .gen, .seed_index(seed_index[3*i+:3]),
            .disable_scramble(disable_scramble || pattern_mode), .precode, .start_block(first), .header(hdr),
            .data_k(codes), .data_in(raw),.controls(stream ? '0 : {special_k,special}), .data_out(tx_data[PIPE_WIDTH*i+:PIPE_WIDTH]),
            .lfsr, .parity, .parity_error(),.retimer_error());
    end
endmodule
