// Base 5.0 4.2.7.3 and 4.2.2.3.2: EDS at the first available
// block end once the 372-block SKP interval expires mid-packet.
module tb_skp_tail #(parameter int W=32);
    timeunit 1ps;
    timeprecision 1ps;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int B=W/4; // x2 link bytes per valid PIPE transfer
    bit clk, rst_n, transmit;
    bit [2:0] gen;
    bit [1:0] ok;
    wire [3:0] rate, power_down, sent, block_offset;
    wire [1:0] idle, tx_valid, ack;
    wire [4:0] timer_pclk;
    wire change, pipe_ready, step, stream_step, pause_req, paused, ready, done;
    wire [2*W-1:0] data, striped;
    wire [3:0] header;
    bit [3:0] last_power=2, last_rate;
    int half_ps;
    always begin
        half_ps=rst_n ? 8000>>timer_pclk : 2000;
        #(half_ps); clk=1; #(half_ps); clk=0;
    end
    always @(posedge clk) begin
        last_power<=power_down; last_rate<=rate;
        if (!rst_n || |ack) ok<=0;
        else if (rate!=last_rate) ok<=3;
    end
    pcie_pipe #(.LANES(2),.PIPE_WIDTH(W),.PCLK_GEN1_KHZ(250000),
        .PCLK_GEN3_KHZ(16000000/W),.PCLK_GEN4_KHZ(W==8 ? 4000000 : 0),
        .HANDSHAKE_ALL_RATES(1)) pipe_ctl(
        .clk,.rst_n,.target_gen(gen),.target_power(4'd0),.detect(1'b0),
        .tx_enable({2{transmit}}),.phy_status({2{!rst_n || power_down!=last_power || |(ack & ok)}}),
        .pclk_change_ok(ok),.clock_request(change),.clock_switched(change),.pclk_change_ack(ack),
        .rx_status(6'd0),.rate,.power_down,.timer_pclk,.ready(pipe_ready),
        .tx_elec_idle(idle),.tx_data_valid(tx_valid),.tx_step(step));

    bit [8*(4096+20)-1:0] packet;
    bit [11:0] seq;
    bit [31:0] lcrc;
    bit full;
    bit [10:0] words;
    pcie_tx_framer #(.LANES(2),.PIPE_WIDTH(W),.MAX_PAYLOAD(4096)) frame(
        .clk,.rst_n,.link_up(transmit),.legacy(1'b0),.link_width(5'd2),
        .valid(1'b1),.is_dllp(1'b0),.packet,.dllp(32'd0),.dwords(words+11'd4),.seq,.lcrc,
        .ready,.sent_tlp(done),.step(stream_step),.pause_req,.block_offset,.paused,.data);
    pcie_lane_map #(.LANES(2),.PIPE_WIDTH(W)) stripe(
        .link_width(5'd2),.lane_base(4'd0),.reversed(1'b0),.data_in(data),.k_in({B{1'b0}}),.data_out(striped));
    pcie_phy_tx #(.LANES(2),.PIPE_WIDTH(W)) tx(
        .clk,.rst_n,.step,.state(pcie_pkg::L0),.gen,.idle,.request(pcie_pkg::OS_DATA),
        .force_exit(1'b0),.reset_interval(1'b0),.in_stream(transmit),.stop_stream(1'b0),
        .stream_paused(paused),.link_id(8'd0),.n_fts(8'd0),.rates(8'd0),.control(8'd0),
        .pad_link(2'd0),.pad_lane(2'd0),.lane_id(16'h0100),.eq(62'd0),.margin(30'd0),
        .test_preset(8'd0),.pattern_status(16'd0),.jitter(2'd0),.loop_noise(2'd0),
        .modified(1'b0),.sos(1'b0),.seed_index(6'd8),.disable_scramble(1'b0),.precode(gen==5),
        .stream_data(striped),.stream_k({B{1'b0}}),.stream_step,.pause_req,.block_offset,.sent,
        .tx_header(header));

    task automatic offer(input int n);
        seq=n;
        words=n==2 ? (full ? 1022 : 1021) : 1024;
        packet[127:0]=request_header(MWR,64'h1_00000000,0,0,0,0,words,15,15);
        lcrc=seq_crc(seq);
        for (int i=0;i<4*(words+4);i++) lcrc=crc_byte(lcrc,packet[8*i+:8]);
        lcrc=~lcrc;
    endtask

    initial begin
        int retired, bytes, blocks;
        bit accepted;
        logic [63:0] tail;
        logic [31:0] last_crc;
        for (int g=3;g<=5;g++) for (int f=0;f<=1;f++) begin
            full=f; blocks=386+f;
            gen=g; rst_n=0; transmit=0;
            repeat(3) @(negedge clk); rst_n=1;
            wait(pipe_ready); @(negedge clk);
            offer(0); transmit=1; retired=0; bytes=0;
            // 4120 + 4120 + 4108 leaves 4 bytes in block 386.
            // With 4112 the LCRC occupies that DW, so EDS needs block 387.
            // A fourth write stays valid through the pause and SKP.
            while (bytes<blocks*32) begin
                @(posedge clk);
                accepted=ready;
                if (step) begin
                    if (!stream_step || sent!=OS_DATA || tx_valid!=3 ||
                        pause_req!==(bytes>=372*32) || (ready && seq>=3))
                        $fatal(1,"Gen%0d W%0d interrupted at byte %0d",g,W,bytes);
                    bytes+=B;
                    tail=64'({data,tail}>>(8*B));
                    if (done) retired++;
                    if (full && bytes==386*32 && tail[63:32]!==last_crc)
                        $fatal(1,"LCRC overwritten at full block end");
                    if (paused!==(bytes==blocks*32)) $fatal(1,"pause at byte %0d",bytes);
                end
                @(negedge clk);
                if (accepted) begin
                    if (seq==2) last_crc=lcrc;
                    offer(seq+1);
                end
            end
            if (retired!=3 || tail!=={EDS_TOKEN,full ? 32'd0 : last_crc})
                $fatal(1,"Gen%0d W%0d got %h at block %0d",g,W,tail,blocks);
            for (int j=0;j<32/B;j++) begin
                do @(posedge clk); while (!step);
                if (sent!=OS_SKP || ready || header!==(j==0 ? {2{HDR_OS}} : 0))
                    $fatal(1,"SKP word %0d",j);
            end
            do @(posedge clk); while (!step);
            if (!ready || sent!=OS_DATA || header!=={2{HDR_DATA}}) $fatal(1,"missing next TLP");
            $display("PASS Gen%0d x2 W%0d PCLK %0d kHz: EDS block %0d, SKP, next TLP",g,W,62500<<timer_pclk,blocks);
            @(negedge clk);
        end
        $finish;
    end
    initial #60us $fatal(1,"SKP tail timeout");
endmodule
