// Base 5.0 4.2.2.5 and 4.2.7.2. Compare parity on the received
// wire bits. Only a complete, well-formed SKP run and tail can check
// or clear the total. Allow a new header at any beat.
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
        localparam int B=W/8;
        wire parity, parity_error;
        wire [W-1:0] decoded;
        wire [3:0] skp_check;
        wire [1:0] retimer_error;
        pcie_lane_codec #(.PIPE_WIDTH(W),.RX(1)) dut(
            .shortened('0),.*,.data_in(data[W-1:0]),.data_k('0),.disable_scramble(1'b0),
            .controls({B'(0),data[W-1:0]}),.lfsr(),.data_out(decoded));
        pcie_os_rx #(.PIPE_WIDTH(W)) parser(
            .shortened('0),.extended(1'b0),.clk,.rst_n,.idle,.step,.gen,.start_block,.header,.symbol_error(1'b0),
            .data_in(decoded),.raw(data[W-1:0]),.data_k('0),.skp_check,
            .keep(),.os_valid(),.os_kind(),.os_tail(),.ts(),.pad_link(),.pad_lane(),
            .inverted(),.margin(),.margin_valid());

        logic in_data, previous_data, total, previous_bit, ctrl;
        logic [4:0] run;
        logic [1:0] tail;
        logic [2:0] saved;
        wire body=start_block ? header==HDR_DATA : in_data;
        wire [7:0] id=gen==5 ? 8'h99 : 8'haa;
        wire skips=start_block ? header==HDR_OS : run!=0 && run<20;
        wire marker=!start_block && run!=0 && run[1:0]==0 &&
                    (data[7:0]==8'he1 || (gen>=4 && data[7:0]==8'h78));
        wire ending=!start_block && (marker || tail!=0);
        wire control=marker ? data[7:0]==8'h78 : ctrl;
        wire check=step && ending && tail+B==4 && (control || gen==3);
        wire [2:0] received=W==32 ? data[15:13] : saved;
        wire coded=gen==5 && precode;
        // XOR of consecutive decoded bits cancels every interior wire bit.
        wire delta=coded ? (start_block || previous_bit) ^ data[W-1] : ^data[W-1:0];
        always_ff @(posedge clk) begin
            if (!rst_n || idle) begin
                in_data<=0; previous_data<=0; previous_bit<=1; run<=0; tail<=0;
            end else if (step) begin
                in_data<=body;
                if (start_block) previous_data<=in_data;
                run<=skips && data[W-1:0]=={B{id}} ? (start_block ? B : run+B) : 0;
                tail<=ending ? tail+B : 0;
                if (marker) ctrl<=control;
                if (W==8 && tail==1) saved<=data[7:5];
                if (W==16 && marker) saved<=data[15:13];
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
            assert((parser.mode==2)==(run!=0) && (parser.mode==3)==(tail!=0));
            if (run!=0) assert(run==parser.count && run<=20 && run%B==0);
            if (tail!=0) begin
                assert(tail==parser.count && tail%B==0);
                assert(parser.history[128-8*tail+:8]==(ctrl ? 8'h78 : 8'he1));
                if (tail>=2) assert(parser.history[128-8*tail+13+:3]==saved);
            end
            if (run!=0 || tail!=0) assert(dut.kind==2);
            assert((dut.kind==0)==in_data);
            assert(skp_check[3]==check);
            if (check) assert(skp_check[2:0]==received);
            assert(dut.after_data==previous_data && (!in_data || dut.prev==previous_bit));
            assert(parity_error==(check && (gen>=4 || previous_data) && received[2]!=total));
            assert(retimer_error==(check && gen>=4 ?
                   {received[0],received[1]} ^ {2{total}} : 0));
            cover(step && body && coded && delta);
            cover(check && gen==3 && parity_error);
            cover(check && gen==5 && retimer_error==2);
            if (W<32) cover(step && start_block && tail>=2 && ctrl && |(saved^{3{total}}));
            cover(step && run==20 && marker && gen==5);
        end
    end
endmodule
