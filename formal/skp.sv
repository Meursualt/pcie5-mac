// Base 5.0 4.2.2.5 and 4.2.7.2. Compare parity on the received
// wire bits, independently of the descrambler. Allow a new header at
// any beat, including immediately after a truncated SKP end marker.
module proof_skp (
    input logic clk, rst_n, step, idle, clear_parity, precode, start_block,
    input logic [2:0] gen, seed_index,
    input logic [1:0] header,
    input logic [31:0] data
);
    import pcie_pkg::*;
    logic started=0;
    always_ff @(posedge clk) started<=1;
    always_comb begin
        if (!started) assume(!rst_n);
        assume(gen>=3 && gen<=5);
        assume(!idle || !step);
        if (start_block) assume(header==HDR_DATA || header==HDR_OS);
    end

    for (genvar W=8;W<=32;W*=2) begin : width
        wire parity, parity_error;
        wire [1:0] retimer_error;
        pcie_lane_codec #(.PIPE_WIDTH(W),.RX(1)) dut(
            .*,.data_in(data[W-1:0]),.data_k('0),.disable_scramble(1'b0),
            .controls({(W/8)'(0),data[W-1:0]}),.lfsr(),.data_out());

        logic in_data, in_skp, previous_data, expect_byte, total, previous_bit;
        logic [1:0] offset;
        wire body=start_block ? header==HDR_DATA : in_data;
        wire skip=start_block ? header==HDR_OS && data[7:0]==(gen==5 ? 8'h99 : 8'haa) : in_skp;
        wire [1:0] pos=start_block ? 0 : offset;
        wire marker=skip && pos==0 && data[7:0]==(gen==3 ? 8'he1 : 8'h78);
        // In 16/32-bit words the parity byte follows in this same word.
        wire check=W==8 ? expect_byte && !start_block : marker;
        wire [2:0] received=W==8 ? data[7:5] : data[15:13];
        wire coded=gen==5 && precode;
        // XOR of consecutive decoded bits cancels every interior wire bit.
        wire delta=coded ? (start_block || previous_bit) ^ data[W-1] : ^data[W-1:0];
        always_ff @(posedge clk) begin
            if (!rst_n || idle) begin
                in_data<=0; in_skp<=0; previous_data<=0; expect_byte<=0;
                offset<=0; previous_bit<=1;
            end else if (step) begin
                in_data<=body; in_skp<=skip; offset<=pos+2'(W/8);
                if (start_block) previous_data<=in_data;
                expect_byte<=W==8 && marker;
                if (body && coded) previous_bit<=data[W-1];
                else if (start_block) previous_bit<=1;
            end
            if (!rst_n || clear_parity) total<=0;
            else if (step) begin
                if (check || (start_block && header==HDR_OS && data[7:0]==8'he1)) total<=0;
                else if (body) total<=total^delta;
            end
        end
        always_comb if (started && rst_n) begin
            assert(parity==total);
            assert(offset%(W/8)==0);
            assert(!expect_byte || (W==8 && in_skp && offset==1));
            assert(dut.pos[1:0]==offset && dut.check_parity==expect_byte);
            assert((dut.kind==0)==in_data && (dut.kind==2)==in_skp);
            assert(dut.after_data==previous_data && (!in_data || dut.prev==previous_bit));
            assert(parity_error==(step && check && (gen>=4 || previous_data) && received[2]!=total));
            assert(retimer_error==(step && check && gen>=4 ?
                   {received[0],received[1]} ^ {2{total}} : 0));
            cover(step && body && coded && delta);
            cover(step && check && gen==3 && parity_error);
            cover(step && check && gen==5 && retimer_error==2);
            if (W==8) cover(step && start_block && expect_byte && skip && total!=data[7]);
        end
    end
endmodule
