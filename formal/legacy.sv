// Base 5.0 section 4.2.1.3. Check each bit in serial wire order.
// COM reloads the seed and a SKP character consumes no LFSR bits.
module proof_legacy (
    input logic clk, rst_n, idle, step, disable_scramble, gen2, isolate,
    input logic [3:0] keys,
    input logic [31:0] data
);
    import pcie_pkg::*;
    logic started=0;
    always_ff @(posedge clk) started<=1;
    always_comb if (!started) assume(!rst_n);
    wire [2:0] gen=gen2 ? 2 : 1;
    for (genvar W=8;W<=32;W*=2) begin : widths
        localparam int B=W/8;
        wire [W-1:0] encoded, decoded;
        wire [22:0] tx_state, rx_state;
        // Packet traffic has no COM, SKP, IDL or FTS. A separated
        // control bus may be zero for any word without these commands.
        wire [B-1:0] command;
        for (genvar j=0;j<B;j++)
            assign command[j]=keys[j] && data[8*j+:8] inside {COM,SKP,IDL,FTS};
        wire [9*B-1:0] controls=isolate && !(|command) ? '0 : {keys[B-1:0],data[W-1:0]};
        pcie_lane_codec #(.PIPE_WIDTH(W)) tx(
            .shortened('0),.clk,.rst_n,.idle,.step,.gen,.disable_scramble,.data_k(keys[B-1:0]),
            .data_in(data[W-1:0]),.skp_check(4'b0),.controls,.data_out(encoded),.lfsr(tx_state),
            .seed_index(3'd0),.precode(1'b0),.start_block(1'b0),.header(2'd0),
            .clear_parity(1'b0),.parity(),.parity_error(),.retimer_error());
        pcie_lane_codec #(.PIPE_WIDTH(W),.RX(1)) rx(
            .shortened('0),.clk,.rst_n,.idle,.step,.gen,.disable_scramble,.data_k(keys[B-1:0]),
            .data_in(encoded),.skp_check(4'b0),.controls({keys[B-1:0],encoded}),.data_out(decoded),.lfsr(rx_state),
            .seed_index(3'd0),.precode(1'b0),.start_block(1'b0),.header(2'd0),
            .clear_parity(1'b0),.parity(),.parity_error(),.retimer_error());

        logic [15:0] state, q;
        logic [3:0] left, remaining;
        logic [W-1:0] expected;
        always_comb begin
            q=state; remaining=left;
            expected=data[W-1:0];
            for (int i=0;i<B;i++) begin
                if (keys[i] && data[8*i+:8]==COM) begin
                    q=16'hffff; remaining=15;
                end else if (keys[i] && data[8*i+:8]==SKP) remaining=0;
                else begin
                    for (int j=0;j<8;j++) begin
                        if (!disable_scramble && !keys[i] && !remaining)
                            expected[8*i+j]=data[8*i+j]^q[15];
                        q={q[14:0],1'b0}^(q[15] ? 16'h39 : 0);
                    end
                    if (keys[i] && (data[8*i+:8]==IDL || data[8*i+:8]==FTS)) remaining=0;
                    else if (remaining) remaining=remaining-1'b1;
                end
            end
        end
        always_ff @(posedge clk)
            if (!rst_n || idle) begin state<=16'hffff; left<=0; end
            else if (step) begin state<=q; left<=remaining; end
        always_comb if (started && rst_n) begin
            assert(tx_state==state && rx_state==state);
            assert(tx.pos==left && rx.pos==left);
            if (step && !idle) begin
                assert(encoded==expected);
                assert(decoded==data[W-1:0]);
            end
        end
    end
endmodule
