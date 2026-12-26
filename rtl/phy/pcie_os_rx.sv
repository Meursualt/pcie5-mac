// Parse one lane after 8b/10b decoding or block synchronization and
// descrambling. Keep marks the data symbols left after removing ordered sets.
module pcie_os_rx #(
    parameter int PIPE_WIDTH = 32
) (
    input  logic clk, rst_n, idle, step,
    input  logic [2:0] gen,
    input  logic start_block,
    input  logic [1:0] header,
    input  logic [PIPE_WIDTH-1:0] data_in,
    input  logic [PIPE_WIDTH/8-1:0] data_k,
    output logic [PIPE_WIDTH/8-1:0] keep,
    output logic os_valid,
    output logic [3:0] os_kind,
    output logic [79:0] ts,
    output logic pad_link, pad_lane, inverted,
    output logic [14:0] margin,
    output logic margin_valid
);
    import pcie_pkg::*;
    localparam int B=PIPE_WIDTH/8;
    localparam logic [2:0] STREAM=0, COLLECT=1, SKIP_RUN=2, SKIP_END=3, WAIT_HDR=4, IDL_TAIL=5;
    logic [2:0] mode, mode_d;
    logic [4:0] count, count_d;
    logic [127:0] shift, shift_d;
    logic [15:0] ks, ks_d;
    logic event_d, inverted_d, pad_link_d, pad_lane_d, margin_ok;
    logic [3:0] kind_d;
    logic [79:0] ts_d;
    logic [14:0] margin_d;
    wire legacy=gen<3;

    always @* begin : extract
        logic [7:0] sym, id;
        logic k, first, second, complement, idl1, idl2, idl3;
        mode_d=mode; count_d=count; shift_d=shift; ks_d=ks;
        keep=0; event_d=0; kind_d=OS_BAD; ts_d=0;
        inverted_d=0; pad_link_d=0; pad_lane_d=0;
        margin_d=0; margin_ok=0;
        id=0; first=0; second=0; complement=0; idl1=0; idl2=0; idl3=0;
        if (!legacy && start_block) begin
            if (mode!=WAIT_HDR && count!=16) event_d=1;
            count_d=0;
            if (header==HDR_DATA) mode_d=STREAM;
            else if (header==HDR_OS) mode_d=data_in[7:0]==skp_id(gen) ? SKIP_RUN : COLLECT;
            else begin
                mode_d=WAIT_HDR;
                event_d=1;
            end
        end
        for (int i=0; i<B; i++) begin
            sym=data_in[8*i+:8];
            k=legacy && data_k[i];
            if (legacy && k && sym==COM) begin
                if (mode_d==COLLECT) event_d=1;
                mode_d=COLLECT;
                count_d=0;
            end else if (legacy && mode_d==SKIP_RUN && !(k && sym==SKP))
                mode_d=STREAM;
            if (mode_d==IDL_TAIL) mode_d=STREAM;
            else if (mode_d==STREAM) begin
                if (legacy || count_d<16) keep[i]=step && !idle;
                else begin event_d=1; mode_d=WAIT_HDR; end
                if (!legacy) count_d=count_d+1'b1;
            end else if (mode_d!=WAIT_HDR) begin
                shift_d={sym,shift_d[127:8]};
                ks_d={k,ks_d[15:1]};
                count_d=count_d+1'b1;
                idl1=ks_d[13] && shift_d[111:104]==IDL;
                idl2=ks_d[14] && shift_d[119:112]==IDL;
                idl3=ks_d[15] && shift_d[127:120]==IDL;
                if (legacy && count_d==2 && k && sym==SKP) begin
                    mode_d=SKIP_RUN;
                    kind_d=OS_SKP;
                    event_d=1;
                end else if (mode_d==SKIP_RUN) begin
                    if (legacy) begin
                        if (count_d>6) begin event_d=1; kind_d=OS_BAD; end
                    end else if (sym!=skp_id(gen) || count_d>20) begin
                        if ((sym==SKP_END || (gen>=4 && sym==SKP_CTL)) &&
                            count_d>=5 && count_d[1:0]==1) begin
                            mode_d=SKIP_END;
                            count_d=1;
                        end else begin event_d=1; mode_d=WAIT_HDR; end
                    end
                end else if (mode_d==SKIP_END) begin
                    if (count_d==4) begin
                        event_d=1;
                        mode_d=WAIT_HDR;
                        kind_d=shift_d[103:96]==SKP_CTL ? OS_CTL : OS_SKP;
                        margin_d={shift_d[127:120],shift_d[118:112]};
                        margin_ok=kind_d==OS_CTL && !(^{shift_d[127:112],shift_d[108:104]})
                           && margin_crc(margin_d)==shift_d[108:104];
                    end
                end else if (legacy && count_d==3 && idl2 && idl3) begin
                    event_d=1;
                    mode_d=IDL_TAIL;
                    kind_d=OS_EIOS;
                end else if (legacy && count_d==4 && idl3 && (idl1 || idl2)) begin
                    event_d=1;
                    mode_d=STREAM;
                    kind_d=OS_EIOS;
                end else if (legacy && count_d==4 && ks_d[15:12]==4'hf &&
                             shift_d[127:104]=={3{FTS}}) begin
                    event_d=1;
                    mode_d=STREAM;
                    kind_d=OS_FTS;
                end else if (!legacy && count_d==4 && shift_d[127:96]=={4{EIOS}}) begin
                    // EIOS may terminate early during entry into electrical idle.
                    event_d=1;
                    mode_d=WAIT_HDR;
                    kind_d=OS_EIOS;
                end else if (count_d==16) begin
                    event_d=1;
                    if (legacy) mode_d=STREAM;
                    else mode_d=WAIT_HDR;
                    ts_d=shift_d[79:0];
                    pad_link_d=shift_d[15:8]==PAD && (!legacy || ks_d[1]);
                    pad_lane_d=shift_d[23:16]==PAD && (!legacy || ks_d[2]);
                    if (legacy) begin
                        id=shift_d[63:56];
                        complement=id==~TS1_ID || id==~TS2_ID;
                        first=id==TS1_ID || id==~TS1_ID;
                        second=id==TS2_ID || id==~TS2_ID;
                        if (ks_d==16'h7fff && shift_d[119:8]=={14{EIE}} && gen==2)
                            kind_d=OS_EIEOS;
                        else if ((first || second) && shift_d[127:56]=={9{id}} &&
                                 (shift_d[55:48]==id || (shift_d[55] ^ complement)) &&
                                 ks_d=={13'b0,pad_lane_d,pad_link_d,1'b1}) begin
                            inverted_d=complement;
                            kind_d=first ? OS_TS1 : OS_TS2;
                        end
                    end else if (shift_d[7:0]==TS1 && shift_d[111:80]=={4{TS1_ID}} &&
                                 !(^shift_d[79:48])) kind_d=OS_TS1;
                    else if (shift_d[7:0]==TS2 && shift_d[111:64]=={6{TS2_ID}} &&
                             (shift_d[63] || shift_d[63:56]==TS2_ID)) kind_d=OS_TS2;
                    else if (shift_d==exit_pattern(gen)) kind_d=OS_EIEOS;
                    else if (shift_d==sds_pattern(gen)) kind_d=OS_SDS;
                    else if (shift_d==FTS_PATTERN) kind_d=OS_FTS;
                end
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mode<=WAIT_HDR; count<=0; shift<=0; ks<=0;
            os_valid<=0; os_kind<=OS_BAD; ts<=0;
            pad_link<=0; pad_lane<=0; inverted<=0; margin<=0; margin_valid<=0;
        end else begin
            os_valid<=0; margin_valid<=0;
            if (idle) begin
                mode<=legacy ? STREAM : WAIT_HDR;
                count<=0;
            end else if (step) begin
                mode<=mode_d; count<=count_d; shift<=shift_d; ks<=ks_d;
                os_valid<=event_d;
                if (event_d) begin
                    os_kind<=kind_d; ts<=ts_d;
                    pad_link<=pad_link_d; pad_lane<=pad_lane_d; inverted<=inverted_d;
                    margin<=margin_d; margin_valid<=margin_ok;
                end
            end
        end
    end
endmodule
