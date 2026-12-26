// A receiver can keep requesting a longer training sequence. Even with
// repeated resets the transmitter must insert an EIEOSQ at 65536 TS1s.
module tb_training_interval;
    import pcie_pkg::*;
    bit clk, rst_n, force_exit, reset_interval;
    bit [5:0] state;
    bit [2:0] gen;
    bit [3:0] request=OS_TS1;
    wire [3:0] sent, block_offset;
    wire [31:0] tx_data;
    wire [1:0] tx_header;
    wire finished;
    always #5 clk=!clk;
    pcie_phy_tx #(.LANES(1)) tx(
        .clk,.rst_n,.state,.gen,.step(rst_n),.idle(!rst_n),.request,
        .force_exit,.reset_interval,.in_stream(1'b0),.stop_stream(1'b0),.stream_paused(1'b0),
        .link_id(8'd0),.lane_id(8'd0),.n_fts(8'd16),.rates(8'h3e),.control(8'd0),
        .pad_link(1'b0),.pad_lane(1'b0),.eq(31'h3282022),.margin(15'd0),
        .test_preset(4'd4),.pattern_status(8'd0),.jitter(1'b0),.loop_noise(1'b0),
        .modified(1'b0),.sos(1'b0),.seed_index(3'd0),.disable_scramble(1'b0),
        .precode(1'b1),.stream_data(32'd0),.stream_k(4'd0),.sent,.finished,
        .block_offset,.tx_data,.tx_header);
    task automatic start(input int speed, phase);
        rst_n=0; gen=speed; state=phase; force_exit=0; reset_interval=0;
        repeat(3) @(negedge clk); rst_n=1;
    endtask
    task automatic take(input int expected);
        do begin
            @(posedge clk);
            if (sent!=expected) $fatal(1,"Gen%0d sent %d expected %d",gen,sent,expected);
            if (gen>=3 && block_offset==0 &&
               (tx_header!==HDR_OS || tx_data[7:0]!==(
                    expected==OS_TS1 ? TS1 : expected==OS_EIEOS ? EIEOS : skp_id(gen))))
                $fatal(1,"wrong ordered set on PIPE");
        end while (!finished);
        @(negedge clk);
    endtask
    initial begin
        int skips;
        start(2,CFG_LANE_WAIT);
        repeat(48) take(OS_TS1);
        state=RC_LOCK; force_exit=1; take(OS_EIEOS); force_exit=0;
        repeat(31) take(OS_TS1);
        take(OS_SKP);
        take(OS_TS1); take(OS_EIEOS);
        start(5,EQ2); reset_interval=1;
        for (int i=0;i<65536;i++) begin
            if (sent==OS_SKP) begin take(OS_SKP); skips++; end
            take(OS_TS1);
        end
        take(OS_EIEOS); take(OS_EIEOS);
        reset_interval=0;
        for (int i=0;i<32;i++) begin
            if (sent==OS_SKP) begin take(OS_SKP); skips++; end
            take(OS_TS1);
        end
        take(OS_EIEOS);
        state=RC_EIOS; request=OS_EIOS;
        take(OS_EIEOS);
        @(posedge clk);
        if (sent!=OS_EIOS || tx_data[7:0]!==EIOS || tx_header!==HDR_OS)
            $fatal(1,"request lost after EIEOS pair");
        if (!skips) $fatal(1,"missing clock compensation");
        $display("PASS training intervals: Gen2 state gating, Gen5 65536 TS1 cap, paired EIEOSQ and rearm");
        $finish;
    end
endmodule
