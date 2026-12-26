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

    always @* begin : transform
        logic [7:0] sym, out_byte;
        logic use_mask, advance, scrambled, wire_bit, k, reset_seed;
        logic signed [10:0] delta;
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
                advance = !(k && sym==SKP);
            end else begin
                use_mask = kind_d==DATA || (kind_d==TRAIN && pos_d!=0);
                advance = kind_d!=SKIPS;
                // Only symbols 0..13 are needed by the training receiver.
                if (!RX && kind_d==TRAIN && (pos_d==14 || pos_d==15)
                    && correct_d[pos_d[0]]) begin
                    use_mask=0;
                    if (pos_d==14) sym=reduce_d ? 8'h20 : 8'hdf;
                    else sym=reduce_d ? 8'h08 : 8'hf7;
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
            delta=0;
            for (int j=0; j<8; j++) begin
                scrambled = sym[j] ^ (use_mask && (legacy ? lfsr_d[15] : lfsr_d[22]));
                wire_bit = scrambled;
                if (use_mask && gen==5 && precode) begin
                    wire_bit= scrambled ^ prev_d;
                    prev_d = RX ? sym[j] : wire_bit;
                end
                out_byte[j]=wire_bit;
                // Parity is taken between scrambling and precoding.
                if (!legacy && kind_d==DATA)
                    parity_d = parity_d ^ (RX ? (wire_bit ^ lfsr_d[22]) : scrambled);
                delta = delta + (wire_bit ? 11'sd1 : -11'sd1);
                if (advance) begin
                    if (legacy)
                        lfsr_d = {7'b0,lfsr_d[14:0],1'b0} ^ (lfsr_d[15] ? 23'h39 : 0);
                    else
                        lfsr_d = {lfsr_d[21:0],1'b0} ^ (lfsr_d[22] ? 23'h210125 : 0);
                end
            end
            data_out[8*i+:8]=out_byte;
            if (legacy) begin
                if (reset_seed) lfsr_d=23'hffff;
                else if (pos_d!=0) pos_d=pos_d-1'b1;
            end else begin
                if (kind_d==EXIT_IDLE && pos_d==15) lfsr_d=seed(seed_index);
                if (!RX && kind_d==TRAIN) begin
                    balance_d = balance_d + delta;
                    if (balance_d>511) balance_d=511;
                    if (balance_d< -511) balance_d=-511;
                    if (pos_d==11) begin
                        reduce_d = balance_d>0;
                        correct_d[0] = balance_d>31 || balance_d< -31;
                        correct_d[1] = balance_d>15 || balance_d< -15;
                    end
                end
                pos_d=pos_d+1'b1;
            end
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
