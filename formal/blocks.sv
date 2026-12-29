// Base 5.0 4.2.2.4 and 4.2.2.5. Compute the transmitted mask one
// bit at a time and check the preceding wire bit on each data bit.
module proof_blocks (
    input logic clk, rst_n, step, idle, precode, start_block, disable_scramble,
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
    localparam logic [7:0][22:0] SEEDS={
        23'h1bb807,23'h0277ce,23'h19cfc9,23'h010f12,
        23'h18c0db,23'h1ec760,23'h0607bb,23'h1dbfbc};
    // Each stage records which of the 23 initial bits contribute.
    // Follow all of them in parallel through the serial feedback taps.
    function automatic logic [54:0][22:0] serial_rows(input int width_bits);
        logic [22:0][22:0] stage;
        stage='0; serial_rows='0;
        for (int j=0;j<23;j++) stage[j][j]=1;
        for (int i=0;i<width_bits;i++) begin
            serial_rows[i]=stage[22];
            stage={stage[21:0],serial_rows[i]};
            stage[21]^=serial_rows[i];
            stage[16]^=serial_rows[i];
            stage[8]^=serial_rows[i];
            stage[5]^=serial_rows[i];
            stage[2]^=serial_rows[i];
        end
        serial_rows[width_bits+:23]=stage;
    endfunction
    for (genvar W=8;W<=32;W*=2) begin : width
        localparam int B=W/8;
        logic [22:0] q;
        logic was_data, was_skip, was_exit, was_ts;
        logic [4:0] offset;
        wire body=start_block ? header==2'b10 : was_data;
        wire skip=start_block ? !body && data[7:0]==(gen==5 ? 8'h99 : 8'haa) : was_skip;
        wire eiexit=start_block ? !body && data[7:0]==0 : was_exit;
        wire ts=start_block ? !body && (data[7:0]==8'h1e || data[7:0]==8'h2d) : was_ts;
        wire [4:0] pos=start_block ? 0 : offset;
        wire reload=eiexit && pos==16-B;
        localparam logic [54:0][22:0] ROWS=serial_rows(W);
        wire [W+22:0] expected;
        for (genvar i=0;i<W+23;i++) assign expected[i]=^(ROWS[i] & q);
        wire [W-1:0] mask=expected[W-1:0];
        wire [22:0] shifted=expected[W+:23];

        always_ff @(posedge clk) begin
            if (!rst_n || idle) begin
                was_data<=0; was_skip<=0; was_exit<=0; was_ts<=0; offset<=0;
                q<=!rst_n ? 23'hffff : SEEDS[seed_index];
            end else if (step) begin
                was_data<=body; was_skip<=skip; was_exit<=eiexit; was_ts<=ts;
                offset<=pos+B;
                if (!skip) q<=reload ? SEEDS[seed_index] : shifted;
            end
        end
        for (genvar R=0;R<2;R++) begin : direction
            wire [W-1:0] result;
            wire [22:0] state;
            pcie_lane_codec #(.PIPE_WIDTH(W),.RX(R)) dut(
                .shortened('0),.*,.data_in(data[W-1:0]),.data_k('0),.clear_parity(1'b0),.skp_check(4'b0),
                .controls({B'(0),data[W-1:0]}),.lfsr(state),.data_out(result),
                .parity(),.parity_error(),.retimer_error());

            logic last;
            wire [W-1:0] encoded=R ? data[W-1:0] : result;
            wire [W-1:0] previous={encoded[W-2:0],start_block || last};
            wire coded=gen==5 && precode;
            always_ff @(posedge clk) if (step) begin
                if (body && coded) last<=encoded[W-1];
                else if (start_block) last<=1;
            end
            always_comb if (started && rst_n) begin
                assert(state==q && dut.pos==offset && offset%B==0);
                assert((dut.kind==0)==was_data && (dut.kind==1)==was_ts);
                assert((dut.kind==2)==was_skip && (dut.kind==3)==was_exit);
                if (was_data) assert(dut.prev==last);
                if (step && body)
                    assert((result ^ data[W-1:0])==(mask ^ (coded ? previous : '0)));
                if (step && !body && !ts) assert(result==data[W-1:0]);
                if (step && ts && pos==0) assert(result[7:0]==data[7:0]);
                cover(step && coded && body && !start_block && !last && |mask);
            end
        end
        always_comb if (started && rst_n) begin
            cover(step && reload && seed_index==7);
            cover(step && start_block && skip && was_data);
        end
    end
endmodule
