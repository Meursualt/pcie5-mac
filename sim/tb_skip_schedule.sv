// Combine packet framing and SKP scheduling. A maximum-size x1 write
// occupies more than three legacy clock compensation intervals.
module tb_skip_schedule;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    bit clk, rst_n, launch;
    bit [2:0] gen;
    bit [32927:0] packet;
    wire [31:0] stream_data, tx_data;
    wire [3:0] stream_k, tx_k, sent, block_offset;
    wire pause_req, stream_paused, stream_step, ready, sent_tlp;
    wire [1:0] tx_header;
    always #5 clk=!clk;
    pcie_tx_framer #(.LANES(1),.MAX_PAYLOAD(4096)) frame(
        .clk,.rst_n,.link_up(rst_n),.legacy(gen<3),.link_width(5'd1),.valid(launch),
        .is_dllp(1'b0),.packet,.dwords(11'd1028),.seq(12'd0),.lcrc(32'h6e3e1a54),
        .ready,.sent_tlp,.step(stream_step),.pause_req,.block_offset,.paused(stream_paused),
        .data(stream_data),.data_k(stream_k));
    pcie_phy_tx #(.LANES(1)) tx(
        .clk,.rst_n,.step(rst_n),.gen,.state(pcie_pkg::L0),.idle(!rst_n),.request(pcie_pkg::OS_DATA),
        .force_exit(1'b0),.reset_interval(1'b0),.in_stream(rst_n),.stop_stream(1'b0),.stream_paused,
        .link_id(8'd0),.n_fts(8'd0),.rates(8'd0),.control(8'd0),.pad_link(1'b0),.pad_lane(1'b0),
        .lane_id(8'd0),.eq(31'd0),.margin(15'd0),.test_preset(4'd4),.pattern_status(8'd0),
        .jitter(1'b0),.loop_noise(1'b0),.modified(1'b0),.sos(1'b0),.seed_index(3'd0),
        .disable_scramble(1'b0),.precode(gen==5),.stream_data,.stream_k,.stream_step,
        .pause_req,.block_offset,.sent,.tx_data,.tx_k,.tx_header);
    task automatic reset_port(input int speed);
        gen=speed; rst_n=0; repeat(2) @(negedge clk); rst_n=1;
    endtask
    task automatic long_write;
        launch=1; #1;
        if (!ready) $fatal(1,"write failed to start");
        @(negedge clk); launch=0;
        for (int n=1;n<1030;n++) begin
            if (sent!=OS_DATA || sent_tlp!==(n==1029)) $fatal(1,"packet interrupted at DW%0d",n);
            @(negedge clk);
        end
    endtask
    initial begin
        packet[127:0]=128'h00000000_01000000_ff000001_00000060;
        for (int i=0;i<1024;i++) packet[128+32*i+:32]=32'h7824c000 ^ i;
        for (int g=1;g<=2;g++) begin
            reset_port(g);
            if (g==2) repeat(300) @(negedge clk);
            long_write();
            for (int n=0;n<g+2;n++) begin
                if (sent!=OS_SKP || tx_data!==32'h1c1c1cbc || tx_k!==15)
                    $fatal(1,"Gen%0d owed consecutive SKP %0d",g,n+1);
                @(negedge clk);
            end
            if (sent!=OS_DATA) $fatal(1,"extra SKP");
        end
        for (int g=3;g<=5;g++) begin
            int blocks;
            reset_port(g); repeat(1400) @(negedge clk); long_write();
            for (int n=0;n<3;n++) begin
                while (!stream_paused) @(negedge clk);
                if (stream_data!==EDS_TOKEN || block_offset!=12) $fatal(1,"missing EDS");
                @(negedge clk);
                if (tx_header!=HDR_OS || tx_data[7:0]!=skp_id(gen)) $fatal(1,"SKP start");
                repeat(3) @(negedge clk);
                if (tx_data[7:0]!==((g>=4 && n==1) ? SKP_CTL : SKP_END))
                    $fatal(1,"Gen%0d SKP alternation %0d",g,n);
                @(negedge clk);
                if (tx_header!=HDR_DATA) $fatal(1,"no Data Block between SKPs");
                if (n==1) begin
                    blocks=1;
                    while (!stream_paused) begin
                        if (block_offset==0) blocks++;
                        @(negedge clk);
                    end
                    if (blocks!=372) $fatal(1,"cadence %0d blocks",blocks);
                end
            end
        end
        $display("PASS SKP scheduling: 4 KiB TLP, legacy accumulation, EDS, alternation and cadence");
        $finish;
    end
    initial #500000 $fatal(1,"SKP scheduling timeout");
endmodule
