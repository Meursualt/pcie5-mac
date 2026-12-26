// Per-lane transform, in transmission order. RX reverses the same data
// path. A symbol advances state only on an accepted PIPE data beat.
module pcie_lane_codec #(
    parameter int PIPE_WIDTH = 32,
    parameter bit RX = 0
) (
    input  logic clk, rst_n, idle, step,
    input  logic [2:0] gen, seed_index,
    input  logic disable_scramble, precode,
    input  logic start_block,
    input  logic [1:0] header,
    input  logic [PIPE_WIDTH/8-1:0] data_k,
    input  logic [PIPE_WIDTH-1:0] data_in,
    output logic [PIPE_WIDTH-1:0] data_out,
    output logic [22:0] lfsr,
    output logic parity, parity_error,
    output logic [1:0] retimer_error
);
    import pcie_pkg::*;
    localparam int B = PIPE_WIDTH/8;
    localparam logic [2:0] DATA=0, TRAIN=1, SKIPS=2, EXIT_IDLE=3, OTHER=4;
    logic [2:0] kind, kind_d;
    logic [4:0] pos, pos_d;
    logic [22:0] lfsr_d;
    logic prev, prev_d, parity_d, check_parity, check_d, after_data;
    logic signed [10:0] balance, balance_d;
    logic [1:0] correct, correct_d;
    logic reduce_ones, reduce_d;
    wire legacy = gen < 3;

    // Gen3+ either advances a whole PIPE word or holds the state.
    // Expand the serial polynomial at elaboration. The low rows emit
    // the scramble mask LSB first, the high rows give the next state.
    localparam int ROWS=PIPE_WIDTH+23;
    function automatic logic [23*ROWS-1:0] expand23();
        logic [22:0] q;
        for (int bit_no=0;bit_no<23;bit_no++) begin
            q=23'b1<<bit_no;
            for (int i=0;i<PIPE_WIDTH;i++) begin
                expand23[23*i+bit_no]=q[22];
                q={q[21:0],1'b0} ^ (q[22] ? 23'h210125 : 23'b0);
            end
            for (int i=0;i<23;i++) expand23[23*(PIPE_WIDTH+i)+bit_no]=q[i];
        end
    endfunction
    localparam logic [23*ROWS-1:0] MATRIX=expand23();
    wire [ROWS-1:0] word;
    for (genvar i=0;i<ROWS;i++) assign word[i]=^(lfsr & MATRIX[23*i+:23]);

    // Legacy COM and SKP can occur at any byte position. None of the
    // low feedback taps can reach the output in these eight shifts.
    function automatic logic [15:0] advance16(input logic [15:0] q);
        logic [15:0] hi;
        hi={8'b0,q[15:8]};
        return {q[7:0],8'b0} ^ hi ^ (hi<<3) ^ (hi<<4) ^ (hi<<5);
    endfunction

    always @* begin : transform
        logic [7:0] sym, out_byte, mask, scrambled;
        logic use_mask, k, reset_seed;
        kind_d=kind; pos_d=pos; lfsr_d=lfsr; prev_d=prev;
        parity_d=parity; check_d=check_parity; parity_error=0; retimer_error=0;
        balance_d=balance; correct_d=correct; reduce_d=reduce_ones;
        if (!legacy && start_block) begin
            pos_d=0;
            prev_d=1;
            if (header==HDR_DATA) kind_d=DATA;
            else if (data_in[7:0]==TS1 || data_in[7:0]==TS2) kind_d=TRAIN;
            else if (data_in[7:0]==skp_id(gen)) kind_d=SKIPS;
            else if (data_in[7:0]==EIEOS) begin
                if (kind==DATA) balance_d=0;
                kind_d=EXIT_IDLE;
            end else begin
                if (data_in[7:0]==SDS) parity_d=0;
                kind_d=OTHER;
            end
        end

        if (!legacy && kind_d!=SKIPS) lfsr_d=word[PIPE_WIDTH+:23];
        for (int i=0; i<B; i++) begin
            sym = data_in[8*i+:8];
            k = legacy && data_k[i];
            reset_seed = k && sym==COM;
            if (legacy) begin
                // COM starts an ordered set. K28.0, K28.1 and K28.3
                // distinguish the short sets from sixteen-symbol training.
                if (reset_seed) pos_d=15;
                else if (k && (sym==SKP || sym==IDL || sym==FTS)) pos_d=0;
                use_mask = !k && pos_d==0 && !disable_scramble;
                for (int j=0;j<8;j++) mask[j]=lfsr_d[15-j];
                if (reset_seed) lfsr_d=23'hffff;
                else if (!(k && sym==SKP)) lfsr_d={7'd0,advance16(lfsr_d[15:0])};
            end else begin
                use_mask = kind_d==DATA || (kind_d==TRAIN && pos_d!=0);
                mask=word[8*i+:8];
                // Only symbols 0..13 are needed by the training receiver.
                if (!RX && kind_d==TRAIN && (pos_d==14 || pos_d==15)
                    && correct[pos_d[0]]) begin
                    use_mask=0;
                    if (pos_d==14) sym=reduce_ones ? 8'h20 : 8'hdf;
                    else sym=reduce_ones ? 8'h08 : 8'hf7;
                end
                if (kind_d==SKIPS) begin
                    if (check_d) begin
                        parity_error = RX && step && (gen>=4 || after_data) && sym[7]!=parity_d;
                        if (RX && step && gen>=4)
                            retimer_error={sym[5],sym[6]} ^ {2{parity_d}};
                        parity_d=0;
                    end
                    check_d = pos_d[1:0]==0 && (gen==3 ? sym==SKP_END : sym==SKP_CTL);
                end
            end
            scrambled=sym ^ (use_mask ? mask : 8'b0);
            out_byte=scrambled;
            if (gen==5 && precode && use_mask) begin
                if (RX) out_byte=scrambled ^ {sym[6:0],prev_d};
                else begin
                    // Parallel prefix XOR of this byte, seeded by the
                    // previous transmitted bit within this block.
                    out_byte=out_byte ^ (out_byte<<1);
                    out_byte=out_byte ^ (out_byte<<2);
                    out_byte=out_byte ^ (out_byte<<4) ^ {8{prev_d}};
                end
                prev_d=RX ? sym[7] : out_byte[7];
            end
            data_out[8*i+:8]=out_byte;
            if (legacy) begin
                if (!reset_seed && pos_d!=0) pos_d=pos_d-1'b1;
            end else begin
                // Parity is taken between scrambling and precoding.
                if (kind_d==DATA) parity_d=parity_d ^ (^(RX ? out_byte ^ mask : scrambled));
                if (kind_d==EXIT_IDLE && pos_d==15) lfsr_d=seed(seed_index);
                if (!RX && kind_d==TRAIN) begin
                    balance_d = balance_d + 11'(2*$countones(out_byte)-8);
                    if (balance_d>511) balance_d=511;
                    if (balance_d< -511) balance_d=-511;
                end
                pos_d=pos_d+1'b1;
            end
        end
        // Symbol 11 ends a word for every supported width. Symbols 14
        // and 15 can therefore use the registered decision.
        if (!RX && !legacy && kind_d==TRAIN && pos_d==12) begin
            reduce_d = balance_d>0;
            correct_d[0] = balance_d>31 || balance_d< -31;
            correct_d[1] = balance_d>15 || balance_d< -15;
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            kind<=OTHER; pos<=0; lfsr<=23'hffff; prev<=1; parity<=0;
            check_parity<=0; after_data<=0; balance<=0; correct<=0; reduce_ones<=0;
        end else if (idle) begin
            kind<=OTHER; pos<=0; lfsr<=legacy ? 23'hffff : seed(seed_index);
            parity<=0; check_parity<=0; after_data<=0; balance<=0;
        end else if (step) begin
            if (start_block) after_data<=kind==DATA;
            kind<=kind_d; pos<=pos_d; lfsr<=lfsr_d; prev<=prev_d; parity<=parity_d;
            check_parity<=check_d; balance<=balance_d; correct<=correct_d; reduce_ones<=reduce_d;
        end
    end
endmodule
