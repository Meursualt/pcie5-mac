// Base 5.0 section 4.2.4.1. Compute disparity one symbol at a time
// from the transmitted bits, independently of the word-wise counter.
module proof_balance (
    input logic clk, rst_n, idle, step, precode, start_block,
    input logic [2:0] gen, seed_index,
    input logic [1:0] header,
    input logic [31:0] data_in
);
    import pcie_pkg::*;
    logic started=0;
    always_ff @(posedge clk) started<=1;
    always_comb begin
        if (!started) assume(!rst_n);
        assume(gen>=3 && gen<=5);
        if (start_block) assume(header==HDR_OS || header==HDR_DATA);
    end
    for (genvar W=8;W<=32;W*=2) begin : widths
        localparam int B=W/8;
        wire [W-1:0] data_out;
        pcie_lane_codec #(.PIPE_WIDTH(W)) dut(
            .shortened('0),.*,.data_in(data_in[W-1:0]),.data_k({B{1'b0}}),.disable_scramble(1'b0),.clear_parity(1'b0),
            .skp_check(4'b0),.controls(header==HDR_DATA ? '0 : {B'(0),data_in[W-1:0]}),
            .lfsr(),.parity(),.parity_error(),.retimer_error());

        logic signed [10:0] score, updated, decision;
        logic training, was_data;
        logic [4:0] offset;
        wire new_ts=header==HDR_OS && (data_in[7:0]==TS1 || data_in[7:0]==TS2);
        wire from_data=start_block && header==HDR_OS && data_in[7:0]==EIEOS && was_data;
        always_comb begin
            updated=score;
            for (int j=0;j<B;j++) begin
                updated=updated+11'(2*$countones(data_out[8*j+:8])-8);
                if (updated>511) updated=511;
                if (updated< -511) updated=-511;
            end
        end

        always_ff @(posedge clk) begin
            if (!rst_n || idle) begin
                training<=0; was_data<=0; score<=0; offset<=0;
            end else if (step) begin
                offset<=start_block ? B : offset+B;
                if (start_block) begin training<=new_ts; was_data<=header==HDR_DATA; end
                if (from_data) score<=0;
                else if (start_block ? new_ts : training) begin
                    score<=updated;
                    if (!start_block && offset==12-B) decision<=updated;
                end
            end
        end
        always_comb if (started && rst_n) begin
            assert(score>= -511 && score<=511);
            assert(dut.balance==score);
            if (dut.measured) assert(dut.before_word>= -511 && dut.before_word<=511);
            assert(offset==dut.pos && (offset & (B-1))==0);
            assert(training==(dut.kind==dut.TRAIN) && was_data==(dut.kind==dut.DATA));
            if (training && offset==12) assert(decision==score);
            if (training && offset>=12 && offset<16 && (W==32 || offset!=12)) begin
                assert(dut.reduce_ones==(decision>0));
                assert(dut.correct[0]==(decision>31 || decision< -31));
                assert(dut.correct[1]==(decision>15 || decision< -15));
                if (!start_block && step && !idle) begin
                    for (int j=0;j<B;j++) begin
                        if (offset+j==14 && (decision>31 || decision< -31))
                            assert(data_out[8*j+:8]==(decision>0 ? 8'h20 : 8'hdf));
                        if (offset+j==15 && (decision>15 || decision< -15))
                            assert(data_out[8*j+:8]==(decision>0 ? 8'h08 : 8'hf7));
                    end
                end
            end
        end
    end
endmodule
