// Base 5.0 4.2.2.5, 4.2.7.2 and Original PIPE 8.14.
// Count accepted prefix and tail bytes separately. A new header may
// interrupt either phase, including a complete replacement tail at W32.
module proof_skp (
    input logic clk, rst_n, step, idle, clear_parity, precode, start_block,
    input logic [2:0] gen, seed_index, rx_status,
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
    wire os=start_block && header==HDR_OS;
    wire [7:0] id=gen==5 ? 8'h99 : 8'haa;
    wire end_id=data[7:0]==8'he1 || (gen>=4 && data[7:0]==8'h78);
    wire bare=os && rx_status==2 && end_id;
    wire first=os && data[7:0]==id;
    wire extra=rx_status==1;

    for (genvar W=8;W<=32;W*=2) begin : width
        localparam int B=W/8;
        wire parity, parity_error, os_valid;
        wire [22:0] lfsr;
        wire [W-1:0] decoded;
        wire [3:0] skp_check, os_kind, os_tail;
        wire [1:0] retimer_error;
        pcie_lane_codec #(.PIPE_WIDTH(W),.RX(1)) dut(
            .shortened(B'(bare)),.*,.data_in(data[W-1:0]),.data_k('0),.disable_scramble(1'b0),
            .controls({B'(0),data[W-1:0]}),.data_out(decoded));
        pcie_os_rx #(.PIPE_WIDTH(W)) parser(
            .shortened(B'(bare)),.extended(extra),.clk,.rst_n,.idle,.step,.gen,.start_block,.header,
            .symbol_error(1'b0),.data_in(decoded),.raw(data[W-1:0]),.data_k('0),.skp_check,
            .keep(),.os_valid,.os_kind,.os_tail,.ts(),.pad_link(),.pad_lane(),
            .inverted(),.margin(),.margin_valid());

        logic in_data, previous_data, total, previous_bit, ctrl, added;
        logic [4:0] run;
        logic [1:0] tail;
        logic [2:0] saved;
        wire body=start_block ? header==HDR_DATA : in_data;
        wire active=run!=0 || tail!=0;
        wire more=!start_block && run!=0;
        wire append=(first || (more && run<24)) && data[W-1:0]=={B{id}};
        // The increase may be reported as late as the marker itself.
        wire marker=bare || (more && end_id && run[1:0]==0 &&
                             (run<=20 || (run==24 && (added || extra))));
        wire ending=marker || (!start_block && tail!=0);
        wire control=marker ? data[7:0]==8'h78 : ctrl;
        wire finish=ending && (marker ? B==4 : tail+B==4);
        wire check=step && finish && (control || gen==3);
        wire [2:0] received=W==32 ? data[15:13] : saved;
        wire compare=gen>=4 || (bare ? in_data : previous_data);
        wire coded=gen==5 && precode;
        // Adjacent XORs cancel every interior wire bit.
        wire delta=coded ? (start_block || previous_bit) ^ data[W-1] : ^data[W-1:0];
        wire skip=first || bare || (!start_block && active);
        logic hold, bad, complete, ctl_done, quiet;
        logic [22:0] prior_lfsr;
        always_ff @(posedge clk) begin
            hold<=rst_n && !idle && (!step || skip);
            prior_lfsr<=lfsr;
            bad<=rst_n && step && ((start_block && active) || ((first || more) && !append && !marker));
            complete<=rst_n && step && finish;
            ctl_done<=control;
            quiet<=rst_n && step && !start_block && (append || (ending && !finish));
            if (!rst_n || idle) begin
                in_data<=0; previous_data<=0; previous_bit<=1; run<=0; tail<=0;
            end else if (step) begin
                in_data<=body;
                if (start_block) previous_data<=in_data;
                run<=append ? (first ? B : run+B) : 0;
                if (append) added<=extra || (more && added);
                tail<=ending && !finish ? (marker ? B : tail+B) : 0;
                if (marker) ctrl<=control;
                if (W==8 && tail==1) saved<=data[7:5];
                if (W==16 && marker) saved<=data[15:13];
                if (body && coded) previous_bit<=data[W-1];
                else if (start_block) previous_bit<=1;
            end else if (run!=0 && extra) added<=1;
            if (!rst_n || clear_parity || check || (step && os && !bare && data[7:0]==8'he1))
                total<=0;
            else if (step && body) total<=total^delta;
        end
        always_comb if (started && rst_n) begin
            assert(parity==total);
            if (hold) assert(lfsr==prior_lfsr);
            if (step && skip) assert(decoded==data[W-1:0]);
            assert((parser.mode==2)==(run!=0) && (parser.mode==3)==(tail!=0));
            if (run!=0) begin
                assert(run==parser.count && run<=24 && run%B==0);
                assert(parser.added==added);
            end
            if (tail!=0) begin
                assert(tail==parser.count && tail%B==0);
                assert(parser.history[128-8*tail+:8]==(ctrl ? 8'h78 : 8'he1));
                if (tail>=2) assert(parser.history[128-8*tail+13+:3]==saved);
            end
            if (quiet) assert(!os_valid);
            if (bad) assert(os_valid && os_kind==OS_BAD);
            if (os_valid && (os_kind==OS_SKP || os_kind==OS_CTL))
                assert(complete && os_tail==OS_DATA);
            if (os_valid && (os_tail==OS_SKP || os_tail==OS_CTL))
                assert(complete && os_kind==OS_BAD);
            if (complete) assert(os_valid && (os_kind==OS_BAD ? os_tail : os_kind)==
                                 (ctl_done ? OS_CTL : OS_SKP));
            if (active) assert(dut.kind==2);
            assert((dut.kind==0)==in_data);
            assert(skp_check[3]==check);
            if (check) assert(skp_check[2:0]==received);
            assert(dut.after_data==previous_data && (!in_data || dut.prev==previous_bit));
            assert(parity_error==(check && compare && received[2]!=total));
            assert(retimer_error==(check && gen>=4 ?
                   {received[0],received[1]} ^ {2{total}} : 0));
            cover(step && body && coded && delta);
            cover(check && gen==5 && received[0]!=total && received[1]==total);
            cover(!step && run==24 && !added && extra);
            cover(step && more && run==24 && !added && end_id && extra);
            cover(step && more && run==24 && !added && end_id && !extra);
            cover(step && more && run==24 && data[W-1:0]=={B{id}});
            if (W==32) begin
                cover(check && bare && gen==3 && in_data && !previous_data && received[2]!=total);
                cover(check && bare && gen==4 && active);
            end else cover(step && bare && tail>=2 && ctrl && |(saved^{3{total}}));
        end
    end
endmodule
