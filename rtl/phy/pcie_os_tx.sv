// One complete ordered set for one lane. Short legacy sets use bytes 0..3.
// Byte 0 is the first byte presented to the per-lane codec.
module pcie_os_tx (
    input  logic [2:0] gen,
    input  logic [3:0] kind,
    input  logic [7:0] link_id, lane_id, n_fts, rates, control,
    input  logic pad_link, pad_lane,
    input  logic [30:0] eq,
    input  logic [22:0] lfsr,
    input  logic parity, after_data,
    input  logic [14:0] margin,
    output logic [127:0] symbols,
    output logic [15:0] data_k
);
    import pcie_pkg::*;
    wire legacy = gen<3;
    wire ts2 = kind==OS_TS2;
    wire [7:0] identifier = ts2 ? TS2_ID : TS1_ID;
    wire [4:0] crc = margin_crc(margin);
    always @* begin
        symbols=0;
        data_k=0;
        case (kind)
            OS_TS1, OS_TS2: begin
                symbols={{10{identifier}},control,rates,n_fts,pad_lane ? PAD : lane_id,
                         pad_link ? PAD : link_id,legacy ? COM : ts2 ? TS2 : TS1};
                if (legacy) begin
                    data_k[2:0]={pad_lane,pad_link,1'b1};
                    if (eq[7]) symbols[55:48]=eq[7:0];
                end else if (ts2) begin
                    symbols[55:48]=eq[7:0];
                    if (eq[15]) symbols[63:56]=eq[15:8];
                end else symbols[79:48]={^eq,eq};
            end
            OS_EIOS, OS_FTS, OS_SKP, OS_CTL: begin
                if (legacy) begin
                    symbols[31:0]={{3{kind==OS_EIOS ? IDL : kind==OS_FTS ? FTS : SKP}},COM};
                    data_k[3:0]=4'hf;
                end else if (kind==OS_EIOS) symbols={16{EIOS}};
                else if (kind==OS_FTS) symbols=FTS_PATTERN;
                else begin
                    symbols[95:0]={12{skp_id(gen)}};
                    if (kind==OS_CTL)
                        symbols[127:96]={margin[14:7],^{margin,crc},margin[6:0],
                                         {3{parity}},crc,SKP_CTL};
                    else
                        symbols[127:96]={lfsr[7:0],lfsr[15:8],after_data ? parity : ~lfsr[22],
                                         lfsr[22:16],SKP_END};
                end
            end
            OS_EIEOS: begin
                symbols=exit_pattern(gen);
                if (legacy) data_k=16'h7fff;
            end
            OS_SDS: symbols=sds_pattern(gen);
            default: ;
        endcase
    end
endmodule
