// Parse one lane after 8b/10b decoding or block synchronization and
// descrambling. Keep marks the data symbols left after removing ordered sets.
module pcie_os_rx #(
    parameter int PIPE_WIDTH = 32
) (
    input  logic clk, rst_n, idle, step, symbol_error, extended,
    input  logic [2:0] gen,
    input  logic start_block,
    input  logic [1:0] header,
    input  logic [PIPE_WIDTH-1:0] data_in, raw,
    input  logic [PIPE_WIDTH/8-1:0] data_k, shortened,
    output logic [PIPE_WIDTH/8-1:0] keep, past_eios,
    output logic os_valid, truncated, drained, collecting,
    output logic [3:0] os_kind, os_tail,
    output logic [79:0] ts,
    output logic pad_link, pad_lane, inverted,
    output logic [14:0] margin,
    output logic margin_valid,
    output logic [3:0] skp_check
);
    import pcie_pkg::*;
    localparam int B=PIPE_WIDTH/8;
    localparam logic [2:0] STREAM=0, COLLECT=1, SKIP_RUN=2, SKIP_END=3, WAIT_HDR=4, IDL_TAIL=5, EXTRA_IDL=6;
    logic [2:0] mode, mode_d;
    logic [1:0] idl_needed, idl_needed_d;
    logic [4:0] count, count_d;
    logic [127:0] history;
    logic [15:0] history_k;
    // Legacy training and EIEOS symbols are never scrambled. Use the
    // raw tail to classify a set before the following data enters deskew.
    wire [127+PIPE_WIDTH:0] window={raw,history};
    wire [15+B:0] window_k={data_k,history_k};
    // K symbols bypass scrambling. Detect control boundaries from PIPE
    // in parallel with the descrambler, using the previous three bytes.
    wire [PIPE_WIDTH+23:0] control_bytes={raw,history[127:104]};
    wire [127:0] latest={data_in,history[127:8*B]};
    wire [31:0] last_dw=latest[127:96];
    logic finished, finished_d, added;
    logic event_d, inverted_d, pad_link_d, pad_lane_d, margin_ok, damaged;
    logic [3:0] kind_d, tail_d;
    logic [79:0] ts_d;
    logic [14:0] margin_d;
    wire legacy=gen<3;
    // A second symbol distinguishes an ordered set from a shortened SKP.
    assign collecting=mode==COLLECT && count>=2;
    // PIPE 5.1 9.4. Gen1 discards all symbols past EIOS until loss
    // of RxValid. Gen2 consumes only the remaining IDL of this set.
    assign drained=gen==1 && mode==IDL_TAIL;
    // The next header exposes the missing end of the previous block.
    assign truncated=!legacy && start_block && mode!=WAIT_HDR && !(mode==STREAM && count==16);

    // Above 5 GT/s the insertion indication can arrive on any PCLK
    // through the end marker. The extra group is provisional until then.
    always_ff @(posedge clk)
        if (!rst_n || idle) added<=0;
        else if (!legacy) added<=extended || (added && !(step && start_block));

    always @* begin : extract
        logic [7:0] sym, id;
        logic [31:0] recent;
        logic [3:0] keys, short_kind;
        logic [127:0] collected;
        logic [15:0] collected_k;
        logic k, first, second, complement, idl1, idl2, idl3, full, suffix;
        logic [1:0] pending;
        logic pl, pn;
        // As in an if condition, only a definite match selects the symbol.
        bit finish_idle, comma, rejected, missed, eieos, training;
        mode_d=mode; count_d=count; idl_needed_d=idl_needed; pending=0; rejected=0; suffix=0;
        keep=0; event_d=0; kind_d=OS_BAD; ts_d=0;
        inverted_d=0; pad_link_d=0; pad_lane_d=0;
        margin_d=0; margin_ok=0; tail_d=OS_DATA;
        skp_check={1'b0,last_dw[15:13]};
        id=0; first=0; second=0; complement=0; idl1=0; idl2=0; idl3=0;
        sym=0; recent=0; keys=0; short_kind=OS_DATA; k=0; full=0;
        // A 16-symbol set ending here began in an earlier word.
        // Align it from the registered count before scanning this word.
        collected=window[8*B+:128]; collected_k=window_k[B+:16];
        for (int i=1;i<B;i++)
            if (legacy && count==5'(16-i)) begin
                collected=window[8*i+:128];
                collected_k=window_k[i+:16];
            end
        finished_d=drained && finished;
        // Select the block decoder only after scanning all byte positions.
        for (int i=0;i<B;i++) begin
            // Only a set completed before this slot can have a suffix.
            suffix=full;
            sym=raw[8*i+:8]; k=data_k[i]; short_kind=OS_DATA;
            recent=control_bytes[8*i+:32];
            keys=window_k[13+i+:4];
            idl1=keys[1] && recent[15:8]==IDL;
            idl2=keys[2] && recent[23:16]==IDL;
            idl3=k && sym==IDL;
            // Check each four-symbol window in parallel with the parser.
            // With two leading COMs the later candidate still has a byte left.
            past_eios[i]=finished_d;
            finished_d=finished_d || drained || (gen==1 && keys[0] && recent[7:0]==COM &&
                  !(keys[1] && recent[15:8]==COM) && ((idl1 && idl2) || (idl3 && (idl1 || idl2))));
            // An IDL may have decoded as COM. Keep the older EIOS
            // candidate alive while parsing the possible new set.
            pending=idl_needed_d;
            idl_needed_d=0;
            missed=pending!=0 && !idl3;
            if (missed) begin
                if (event_d) tail_d=OS_BAD;
                else begin event_d=1; kind_d=OS_BAD; end
            end
            // IDL and COM are mutually exclusive. Decode both alongside
            // the current mode so each byte makes one state selection.
            finish_idle=pending==1 && idl3;
            comma=k && sym==COM && mode_d!=IDL_TAIL;
            casez ({finish_idle,comma,mode_d})
                5'b10???: begin
                    short_kind=OS_EIOS;
                    // COM COM IDL IDL may also end in a third IDL.
                    mode_d=gen==1 ? IDL_TAIL : mode_d==COLLECT && count_d==2 ? EXTRA_IDL : STREAM;
                end
                5'b01???: begin
                    if (shortened[i]) short_kind=OS_SKP;
                    if (mode_d==COLLECT) begin
                        if (count_d==1) idl_needed_d=2;
                        else if (count_d==2 && idl2) idl_needed_d=1;
                        else short_kind=OS_BAD;
                    end
                    mode_d=shortened[i] ? SKIP_RUN : COLLECT;
                    count_d=1;
                end
                {2'b00,STREAM}: keep[i]=step && !idle;
                {2'b00,SKIP_RUN}: if (k && sym==SKP) begin
                    if (count_d<{4'd3,extended}) count_d=count_d+1'b1;
                    else short_kind=OS_BAD;
                end else begin
                    mode_d=STREAM;
                    if (count_d==2 && idl3) idl_needed_d=1;
                    else keep[i]=step && !idle;
                end
                {2'b00,IDL_TAIL}: if (gen!=1) mode_d=STREAM;
                {2'b00,EXTRA_IDL}: begin
                    mode_d=STREAM;
                    keep[i]=step && !idle && !idl3;
                end
                {2'b00,COLLECT}: begin
                    if (pending==2 && idl3) idl_needed_d=1;
                    case (count_d)
                        1: if (k && sym==SKP) begin mode_d=SKIP_RUN; short_kind=OS_SKP; end
                        2: if (idl2 && idl3) begin mode_d=IDL_TAIL; short_kind=OS_EIOS; end
                        3: begin
                            if (idl3 && (idl1 || idl2)) begin
                                mode_d=gen==1 ? IDL_TAIL : STREAM;
                                short_kind=OS_EIOS;
                            end else if (keys==4'hf && recent[31:8]=={3{FTS}}) begin
                                mode_d=STREAM; short_kind=OS_FTS;
                            end
                        end
                        15: begin full=1; mode_d=STREAM; end
                        default: ;
                    endcase
                    count_d=count_d+1'b1;
                end
                default: ;
            endcase
            // Do not splice the rest of a failed set's word onto
            // the earlier data before OS_BAD becomes visible.
            if (missed || rejected) keep[i]=0;
            rejected=|{rejected,missed,short_kind==OS_BAD};
            if (short_kind!=OS_DATA) begin
                if (event_d) tail_d=short_kind;
                else begin event_d=1; kind_d=short_kind; end
            end
        end
        // Long legacy sets begin in an earlier word. Decode their
        // trailing bytes in parallel with the block receiver.
        pl=collected[15:8]==PAD && collected_k[1];
        pn=collected[23:16]==PAD && collected_k[2];
        id=collected[63:56];
        complement=id==~TS1_ID || id==~TS2_ID;
        first=id==TS1_ID || id==~TS1_ID;
        second=id==TS2_ID || id==~TS2_ID;
        eieos=collected_k==16'h7fff && collected[119:8]=={14{EIE}} && gen==2;
        training=(first || second) && collected[127:56]=={9{id}} &&
                 (collected[55:48]==id || (collected[55] ^ complement)) &&
                 collected_k=={13'b0,pn,pl,1'b1};

        if (legacy && full && !damaged && !symbol_error) begin
            if (event_d) tail_d=kind_d;
            event_d=1; kind_d=OS_BAD;
            ts_d=collected[79:0]; pad_link_d=pl; pad_lane_d=pn;
            if (eieos) kind_d=OS_EIEOS;
            else if (training) begin
                inverted_d=complement;
                kind_d=first ? OS_TS1 : OS_TS2;
            end
        end
        if (&{suffix,!damaged,!symbol_error,!eieos,!training}) keep=0;
        // An additional short set must not overwrite an earlier
        // failure when all three events occupy the same PIPE word.
        if (rejected && kind_d!=OS_BAD) tail_d=OS_BAD;
        if (!legacy) begin
            mode_d=mode; count_d=count; idl_needed_d=idl_needed;
            keep=0; event_d=0; kind_d=OS_BAD; tail_d=OS_DATA; full=0;
            // All block boundaries and all legal SKP tails are aligned
            // to a PIPE word. Advance the entire word in one decision.
            if (start_block) begin
                if (truncated) event_d=1;
                count_d=0;
                if (header==HDR_DATA) mode_d=STREAM;
                else if (header==HDR_OS)
                    mode_d=shortened[0] ? SKIP_END : raw[7:0]==skp_id(gen) ? SKIP_RUN : COLLECT;
                else begin mode_d=WAIT_HDR; event_d=1; end
            end
            // SKP sets bypass the scrambler and Gen5 precoder.
            if (mode_d==SKIP_RUN) begin
                if (count_d>=4 && count_d[1:0]==0 && (count_d<24 || added || extended) &&
                    (raw[7:0]==SKP_END || (gen>=4 && raw[7:0]==SKP_CTL))) begin
                    mode_d=SKIP_END; count_d=0;
                end else if (raw!={B{skp_id(gen)}} || count_d>=24) begin
                    event_d=1; mode_d=WAIT_HDR;
                end
            end
            if (mode_d!=WAIT_HDR) count_d=count_d+5'(B);
            case (mode_d)
                STREAM: begin
                    if (count_d<=16) keep={B{step && !idle && !truncated}};
                    else begin event_d=1; mode_d=WAIT_HDR; end
                end
                SKIP_END: if (count_d==4) begin
                    // In a 32-bit word an entire reduced SKP can coincide
                    // with detection of an incomplete preceding block.
                    short_kind=last_dw[7:0]==SKP_CTL ? OS_CTL : OS_SKP;
                    if (event_d) tail_d=short_kind;
                    else kind_d=short_kind;
                    event_d=1; mode_d=WAIT_HDR;
                    // Only a complete accepted tail compares and resets parity.
                    skp_check[3]=step && !idle && (gen==3 || short_kind==OS_CTL);
                    margin_d={last_dw[31:24],last_dw[22:16]};
                    margin_ok=short_kind==OS_CTL && !(^{last_dw[31:16],last_dw[12:8]})
                        && margin_crc(margin_d)==last_dw[12:8];
                end
                COLLECT: begin
                    if (count_d==4 && last_dw=={4{EIOS}}) begin
                        // Preserve OS_BAD before a one-word EIOS.
                        if (event_d) tail_d=OS_EIOS;
                        else kind_d=OS_EIOS;
                        event_d=1; mode_d=WAIT_HDR;
                    end else if (count_d==16) begin full=1; mode_d=WAIT_HDR; end
                end
                default: ;
            endcase
        end
        if (!legacy && full && !damaged && !symbol_error) begin
            if (event_d) tail_d=kind_d;
            event_d=1; kind_d=OS_BAD;
            ts_d=latest[79:0];
            pad_link_d=latest[15:8]==PAD;
            pad_lane_d=latest[23:16]==PAD;
            if (latest[7:0]==TS1 && latest[111:80]=={4{TS1_ID}} &&
                         !(^latest[79:48])) kind_d=OS_TS1;
            else if (latest[7:0]==TS2 && latest[111:64]=={6{TS2_ID}} &&
                     (latest[63] || latest[63:56]==TS2_ID)) kind_d=OS_TS2;
            else if (latest==exit_pattern(gen)) kind_d=OS_EIEOS;
            else if (latest==sds_pattern(gen)) kind_d=OS_SDS;
            else if (latest==FTS_PATTERN) kind_d=OS_FTS;
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mode<=WAIT_HDR; finished<=0; count<=0; idl_needed<=0; damaged<=0; history<=0; history_k<=0;
            os_valid<=0; os_kind<=OS_BAD; ts<=0; os_tail<=OS_DATA;
            pad_link<=0; pad_lane<=0; inverted<=0; margin<=0; margin_valid<=0;
        end else begin
            // A second short event shares this beat with the first.
            // Preserve a failure even if a third event follows.
            os_valid<=0; os_tail<=OS_DATA;
            margin_valid<=0;
            if (idle) begin
                mode<=legacy ? STREAM : WAIT_HDR;
                history_k<=0; finished<=0; count<=0; idl_needed<=0; damaged<=0;
            end else if (step) begin
                finished<=finished_d;
                // A PHY may report bad disparity while returning the original
                // bytes. Carry the fault only while collecting the same set.
                damaged<=mode_d==COLLECT && (symbol_error || (damaged && count_d>5'(B)));
                mode<=mode_d; count<=count_d; idl_needed<=idl_needed_d;
                history<=latest;
                // Qualify only the saved K bits. In the current beat the
                // entire byte scan is already bypassed for block encoding.
                history_k<={legacy ? data_k : B'(0),history_k[15:B]};
                if (event_d) begin
                    os_valid<=1; os_kind<=kind_d; os_tail<=tail_d; ts<=ts_d;
                    pad_link<=pad_link_d; pad_lane<=pad_lane_d; inverted<=inverted_d;
                    margin<=margin_d; margin_valid<=margin_ok;
                end
            end
        end
    end
endmodule
