// Per-lane transform, in transmission order. RX reverses the same data
// path. A symbol advances state only on an accepted PIPE data beat.
module pcie_lane_codec #(
    parameter int PIPE_WIDTH = 32,
    parameter bit RX = 0
) (
    input  logic clk, rst_n, idle, step, clear_parity,
    // Complete applicable SKP, followed by local, first and second parity.
    input  logic [3:0] skp_check,
    input  logic [2:0] gen, seed_index,
    input  logic disable_scramble, precode,
    input  logic start_block,
    input  logic [1:0] header,
    input  logic [PIPE_WIDTH/8-1:0] data_k, shortened,
    input  logic [PIPE_WIDTH-1:0] data_in,
    // Ordered-set K bits and symbols, zero for TX packet traffic.
    input  logic [PIPE_WIDTH+PIPE_WIDTH/8-1:0] controls,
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
    logic prev, prev_d, parity_d, after_data;
    logic [1:0] correct;
    logic reduce_ones;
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
        return (q<<8) ^ ((hi ^ (hi<<3)) ^ ((hi<<4) ^ (hi<<5)));
    endfunction

    // The balance saturates after each symbol. At most 32 bits change
    // in one beat, so only one rail can be reached. Clamp once using
    // the extreme prefix, retaining later movement away from that rail.
    function automatic logic signed [10:0] update_balance(
        input logic signed [10:0] level, input logic [PIPE_WIDTH-1:0] encoded);
        logic signed [10:0] sum, peak, low;
        sum=0; peak=0; low=0;
        for (int i=0;i<B;i++) begin
            sum=sum+11'(2*$countones(encoded[8*i+:8])-8);
            if (sum>peak) peak=sum;
            if (sum<low) low=sum;
        end
        if (level+peak>511) return 11'sd511+sum-peak;
        if (level+low< -511) return -11'sd511+sum-low;
        return level+sum;
    endfunction

    always @* begin : transform
        logic [7:0] sym, mask;
        logic [PIPE_WIDTH-1:0] symbols, apply_mask, scrambled, prefix;
        logic k, use_mask;
        sym=0; k=0; mask=0; use_mask=0; apply_mask=0;
        symbols=data_in; scrambled=0; prefix=0; data_out=0;
        kind_d=kind; pos_d=pos; lfsr_d=lfsr; prev_d=prev;
        parity_d=parity;
        if (legacy) begin
            for (int i=0;i<B;i++) begin
                sym=controls[8*i+:8]; k=controls[PIPE_WIDTH+i];
                for (int j=0;j<8;j++) mask[j]=lfsr_d[15-j];
                data_out[8*i+:8]=data_in[8*i+:8] ^ (!data_k[i] && pos_d==0 && !disable_scramble ? mask : 8'b0);
                // Even a lone COM reseeds the LFSR below.
                if (k && sym==COM) pos_d=RX && shortened[i] ? 0 : 15;
                else if (k && (sym==SKP || sym==IDL || sym==FTS)) pos_d=0;
                else if (pos_d!=0) pos_d=pos_d-1'b1;
                lfsr_d=(k && sym==COM) ? 23'hffff :
                       (k && sym==SKP) ? lfsr_d : {7'd0,advance16(lfsr_d[15:0])};
            end
        end else begin
            if (start_block) begin
                pos_d=0;
                prev_d=1;
                if (header==HDR_DATA) kind_d=DATA;
                else if (controls[7:0]==TS1 || controls[7:0]==TS2) kind_d=TRAIN;
                else if (controls[7:0]==skp_id(gen) || (RX && shortened[0])) kind_d=SKIPS;
                else if (controls[7:0]==EIEOS) kind_d=EXIT_IDLE;
                else begin
                    if (controls[7:0]==SDS) parity_d=0;
                    kind_d=OTHER;
                end
            end
            if (kind_d!=SKIPS) lfsr_d=word[PIPE_WIDTH+:23];
            for (int i=0;i<B;i++) begin
                use_mask=kind_d==DATA || (kind_d==TRAIN && pos_d!=0);
                // A DC correction bypasses both scrambling and precoding.
                if (!RX && kind_d==TRAIN && (pos_d==14 || pos_d==15) && correct[pos_d[0]]) begin
                    use_mask=0;
                    symbols[8*i+:8]=pos_d==14 ? (reduce_ones ? 8'h20 : 8'hdf) :
                                                 (reduce_ones ? 8'h08 : 8'hf7);
                end
                apply_mask[8*i+:8]={8{use_mask}};
                if (kind_d==EXIT_IDLE && pos_d==15) lfsr_d=seed(seed_index);
                pos_d=pos_d+1'b1;
            end
            if (RX) begin
                scrambled=symbols ^ (word[PIPE_WIDTH-1:0] & apply_mask);
                data_out=scrambled;
                if (gen==5 && precode)
                    for (int i=0;i<B;i++) if (apply_mask[8*i]) begin
                        data_out[8*i+:8]=scrambled[8*i+:8] ^ {symbols[8*i+:7],prev_d};
                        prev_d=symbols[8*i+7];
                    end
            end else begin
                // Form the full DATA word once, before choosing bypass
                // symbols. A DC correction never enters the precoder.
                scrambled=data_in ^ word[PIPE_WIDTH-1:0];
                // A bypassed symbol contributes no bits to the prefix.
                for (int j=0;j<PIPE_WIDTH;j++)
                    prefix[j]=^{prev_d,scrambled & apply_mask & ({PIPE_WIDTH{1'b1}}>>(PIPE_WIDTH-1-j))};
                if (gen==5 && precode) prev_d=prefix[PIPE_WIDTH-1];
                else prefix=scrambled;
                data_out=symbols;
                for (int i=0;i<B;i++) if (apply_mask[8*i])
                    data_out[8*i+:8]=prefix[8*i+:8];
            end
            // DATA masks every byte. On RX the precoder's adjacent XORs
            // cancel in pairs, leaving only the incoming and outgoing bits.
            if (kind_d==DATA) begin
                if (!RX) parity_d=^{parity,scrambled};
                else if (gen==5 && precode)
                    parity_d=^{parity,data_in[PIPE_WIDTH-1],start_block || prev};
                else parity_d=^{parity,data_in};
            end
        end
    end

    // Base 5.0 4.2.7.2. Compare and clear only on the final accepted
    // word. A malformed or interrupted set has no parity event.
    // A four-symbol SKP can start and finish on this edge.
    wire follows_data=start_block ? kind==DATA : after_data;
    assign parity_error=RX && skp_check[3] && (gen>=4 || follows_data) && skp_check[2]!=parity;
    assign retimer_error=RX && skp_check[3] && gen>=4 ?
                         {skp_check[0],skp_check[1]} ^ {2{parity}} : 0;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) parity<=0;
        else if (clear_parity || skp_check[3]) parity<=0;
        else if (step && !idle) parity<=parity_d;

    // Count an accepted TS word from a register, off the stream data
    // path. The word ending at symbol 11 determines the correction.
    logic [PIPE_WIDTH-1:0] training_word;
    logic signed [10:0] before_word;
    logic measured;
    wire signed [10:0] balance=measured ? update_balance(before_word,training_word) : 11'sd0;
    // A word moves the score by at most 32. If it hit either rail,
    // clipping cannot change the sign or either correction threshold.
    wire signed [10:0] raw=before_word+11'(2*$countones(training_word)-PIPE_WIDTH);
    wire signed [10:0] decision=PIPE_WIDTH==32 ? (measured ? raw : 11'sd0) : balance;
    wire [2:0] adjust={decision>0,decision>15 || decision< -15,decision>31 || decision< -31};
    if (PIPE_WIDTH==32) begin
        // Symbols 12..15 are sent together on the very next beat.
        assign {reduce_ones,correct}=adjust;
    end else begin
        always_ff @(posedge clk) if (step && pos==12) {reduce_ones,correct}<=adjust;
    end
    always_ff @(posedge clk) if (step && !RX && !legacy && kind_d==TRAIN) begin
        training_word<=data_out;
        before_word<=balance;
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            kind<=OTHER; pos<=0; lfsr<=23'hffff; prev<=1;
            after_data<=0; measured<=0;
        end else if (idle) begin
            kind<=OTHER; pos<=0; lfsr<=legacy ? 23'hffff : seed(seed_index);
            after_data<=0; measured<=0;
        end else if (step) begin
            if (start_block) after_data<=kind==DATA;
            kind<=kind_d; pos<=pos_d; lfsr<=lfsr_d; prev<=prev_d;
            if (!legacy && start_block && kind==DATA && kind_d==EXIT_IDLE) measured<=0;
            else if (!RX && !legacy && kind_d==TRAIN) measured<=1;
        end
    end
endmodule
