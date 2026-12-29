// Combine packet framing and SKP scheduling. A maximum-size x1 write
// occupies more than three legacy clock compensation intervals.
module tb_skip_schedule #(parameter int N=1, W=32, parameter bit STOP=0);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    localparam int BEATS=128/W;
    bit clk, rst_n, launch, stop, gap, lock, force_exit;
    wire [5:0] state=lock ? RC_LOCK : stop ? RC_EXIT : L0;
    bit [2:0] gen;
    bit [32927:0] packet;
    wire [N*W-1:0] stream_data, tx_data;
    bit [31:0] history;
    wire [31:0] last_dw=32'({stream_data,history}>>(N*W));
    wire [N*W/8-1:0] stream_k, tx_k;
    wire [3:0] sent, block_offset;
    wire pause_req, stream_paused, stream_step, ready, sent_tlp;
    wire [2*N-1:0] tx_header;
    always @(posedge clk) if (stream_step) history<=last_dw;
    always #5 clk=!clk;
    pcie_tx_framer #(.LANES(N),.PIPE_WIDTH(W),.MAX_PAYLOAD(4096)) frame(
        .clk,.rst_n,.link_up(rst_n),.legacy(gen<3),.link_width(5'(N)),.valid(launch),
        .is_dllp(1'b0),.packet,.dllp(32'd0),.dwords(11'd1028),.seq(12'd0),.lcrc(32'h6e3e1a54),
        .ready,.sent_tlp,.step(stream_step),.pause_req,.block_offset,.paused(stream_paused),
        .data(stream_data),.data_k(stream_k));
    pcie_phy_tx #(.LANES(N),.PIPE_WIDTH(W)) tx(
        .clk,.rst_n,.step(rst_n && !gap),.gen,.state,.idle({N{!rst_n}}),.request(lock ? pcie_pkg::OS_TS1 : pcie_pkg::OS_DATA),
        .force_exit,.reset_interval(1'b0),.in_stream(rst_n && !lock),.stop_stream(stop),.stream_paused,
        .link_id(8'd0),.n_fts(8'd0),.rates(8'd0),.control(8'd0),.pad_link({N{1'b0}}),.pad_lane({N{1'b0}}),
        .lane_id({N{8'd0}}),.eq({N{31'd0}}),.margin({N{15'd0}}),.test_preset({N{4'd4}}),.pattern_status({N{8'd0}}),
        .jitter({N{1'b0}}),.loop_noise({N{1'b0}}),.modified(1'b0),.sos(1'b0),.seed_index({N{3'd0}}),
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
    // A request to leave L0 arrives just after the EDS committing
    // us to a SKP. A sync header pause may delay the first SKP word.
    task automatic stop_after_eds(input int speed, input bit second, stall);
        logic [127:0] pattern;
        lock=0; stop=0; gap=0;
        reset_port(speed);
        do @(negedge clk); while (!stream_paused);
        if (second) begin
            repeat(BEATS+1) @(negedge clk);
            while (!stream_paused) @(negedge clk);
        end
        if (last_dw!==EDS_TOKEN || block_offset!=16-W/8) $fatal(1,"no EDS before stop");
        @(negedge clk); stop=1; gap=stall;
        if (stall) begin @(negedge clk); gap=0; end
        #1;
        if (sent!==(second && speed>=4 ? OS_CTL : OS_SKP) || tx_header!=={N{HDR_OS}})
            $fatal(1,"Gen%0d lost SKP after EDS on stop",speed);
        repeat(BEATS) @(negedge clk);
        if (sent!=OS_DATA || tx_header!={N{HDR_DATA}}) $fatal(1,"no data between SKP and EIEOS");
        repeat(BEATS-1) @(negedge clk);
        if (!stream_paused || last_dw!==EDS_TOKEN) $fatal(1,"stop missed second EDS");
        @(negedge clk); stop=0; lock=1; force_exit=1; #1;
        pattern=exit_pattern(gen);
        repeat (speed==5 ? 2 : 1) begin
            for (int j=0;j<BEATS;j++) begin
                if (sent!=OS_EIEOS || tx_data!=={N{pattern[j*W+:W]}} ||
                    tx_header!==(j==0 ? {N{HDR_OS}} : 0)) $fatal(1,"bad EIEOS word %0d",j);
                @(negedge clk);
            end
            force_exit=0; #1;
        end
        if (sent!=OS_TS1) $fatal(1,"missing TS1 after EIEOS");
    endtask
    initial begin
        if (STOP) begin
            for (int g=3;g<=5;g++) for (int i=0;i<4;i++) stop_after_eds(g,i[0],i[1]);
            $display("PASS x%0d W%0d SKP/Recovery: 12 EDS collisions and full EIEOS",N,W);
            $finish;
        end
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
    initial #(500000*(32/W)) $fatal(1,"SKP scheduling timeout");
endmodule
