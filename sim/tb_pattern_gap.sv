// Base 5.0 4.2.6.2.2. The same two half-patterns arrive on both
// lanes. Lane 0 loses symbol lock while lane 1 only pauses the PIPE.
module tb_pattern_gap #(parameter int G=2,W=32);
    import pcie_pkg::*;
    localparam int B=W/8;
    bit clk, rst_n;
    bit [1:0] valid=3, accept;
    bit [5:0] errors;
    bit [W-1:0] data;
    bit [B-1:0] keys;
    wire [15:0] status;
    wire [2*W-1:0] tx_data;
    wire [2*B-1:0] tx_k;
    wire [1:0] start;
    always #5 clk=!clk;

    pcie_phy_rx #(.LANES(2),.PIPE_WIDTH(W)) rx(
        .clk,.rst_n,.state(pcie_pkg::POLL_COMPLIANCE),.gen(3'(G)),.disable_scramble(1'b0),
        .precode(1'b0),.check_pattern(1'b1),.pattern_status(status),.seed_index(6'd8),
        .rx_valid(valid),.rx_data_valid(accept),.rx_start_block(2'd0),.rx_elec_idle(2'd0),
        .rx_header(4'd0),.rx_status(errors),.rx_data({2{data}}),.rx_k({2{keys}}),
        .active(2'b11),.link_width(5'd2),.lane_base(4'd0),.reversed(1'b0),
        .clear_runs(1'b0),.capture_data(1'b0),.framing_error(1'b0));
    pcie_phy_tx #(.LANES(2),.PIPE_WIDTH(W)) tx(
        .clk,.rst_n,.step(1'b1),.state(pcie_pkg::POLL_COMPLIANCE),.gen(3'(G)),.idle(2'd0),
        .request(pcie_pkg::OS_PATTERN),.force_exit(1'b0),.reset_interval(1'b0),.in_stream(1'b0),
        .stop_stream(1'b0),.stream_paused(1'b0),.link_id(8'd0),.n_fts(8'd0),.rates(8'd0),
        .control(8'd0),.pad_link(2'd0),.pad_lane(2'd0),.lane_id(16'h0100),.eq(62'd0),
        .margin(30'd0),.test_preset(8'd0),.pattern_status(status),.jitter(2'd0),.loop_noise(2'd0),
        .modified(1'b1),.sos(1'b0),.seed_index(6'd8),.disable_scramble(1'b0),.precode(1'b0),
        .stream_data({2*W{1'b0}}),.stream_k({2*B{1'b0}}),.tx_compliance(start),.tx_data,.tx_k);

    task automatic send(input logic [31:0] word_in,input logic [3:0] k);
        accept=3;
        for (int j=0;j<4;j+=B) begin
            data=word_in[8*j+:W]; keys=k[j+:B];
            @(negedge clk);
        end
        accept=0;
    endtask

    // Decode the repeated error symbols directly from a transmitted
    // 16-symbol group. A delayed lane starts with four extra commas.
    task automatic report(input logic [15:0] expected);
        logic [127:0] bytes[0:1];
        logic [15:0] codes[0:1];
        do @(negedge clk); while (start!=3);
        for (int j=0;j<16;j+=B) begin
            for (int i=0;i<2;i++) begin
                bytes[i][8*j+:W]=tx_data[i*W+:W];
                codes[i][j+:B]=tx_k[i*B+:B];
            end
            @(negedge clk);
        end
        for (int i=0;i<2;i++) begin
            int first;
            first=codes[i][3:0]==15 ? 4 : 0;
            for (int j=first;j<=8;j+=8)
                if (codes[i][j+:6]!==6'h05 || bytes[i][8*j+:48]!=={{2{expected[i*8+:8]}},32'h4abcb5bc})
                    $fatal(1,"Gen%0d W%0d lane %0d ERR pair %h expected %h",G,W,i,bytes[i][8*j+32+:16],expected[i*8+:8]);
        end
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        send(32'hb5bc0000,4);
        valid=2;
        @(negedge clk); valid=3;
        send(32'h00004abc,1);
        errors=6'b111111; accept=3;
        @(negedge clk); errors=0; accept=0;
        report(16'h8100);
        send(32'hb5bc0000,4);
        repeat(2) @(negedge clk);
        send(32'h00004abc,1);
        valid=0; @(negedge clk); valid=3;
        errors=6'b111111; accept=3;
        @(negedge clk); errors=0; accept=0;
        report(16'h8281);
        $display("PASS Gen%0d W%0d: independent lock, PIPE pause, ERR pairs",G,W);
        $finish;
    end
    initial begin
        repeat(200) @(posedge clk);
        $fatal(1,"pattern timeout");
    end
endmodule
