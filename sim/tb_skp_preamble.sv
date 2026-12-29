// A maximum write ends in the EDS block preceding Recovery. Move the
// last TS2 across the 372-block SKP schedule without changing the timer.
module tb_skp_preamble #(parameter int W=32);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    bit clk, rst_n, enable, ok, offer, stop_stream, force_exit;
    bit [2:0] gen;
    bit [3:0] power_q=2, rate_q;
    bit [5:0] state;
    wire [3:0] power_down, rate, block_offset, sent;
    wire change, ack, started, idle, step, pipe_ready, tx_valid, finished;
    wire stream_step, pause_req, paused, ready, sent_tlp;
    wire [W-1:0] data, tx_data;
    wire [1:0] tx_header;
    bit [32927:0] packet;
    bit [31:0] crc;
    // Match the LTSSM handshake. A Standard SKP consumes neither a TS2
    // nor an element of the Control SKP / SDS preamble.
    bit ctl_done, sds_done;
    wire [3:0] request=state==RC_LOCK ? OS_TS1 : state==RC_CONFIG ? OS_TS2 :
        state==RC_IDLE && gen>=4 && !ctl_done ? OS_CTL :
        state==RC_IDLE && !sds_done ? OS_SDS : OS_DATA;
    always #5 clk=!clk;
    always @(posedge clk) begin
        power_q<=power_down; rate_q<=rate;
        if (!rst_n || ack) ok<=0;
        else if (rate!=rate_q) ok<=1;
        if (state!=RC_IDLE) begin ctl_done<=0; sds_done<=0; end
        else if (finished) begin
            if (sent==OS_CTL) ctl_done<=1;
            if (sent==OS_SDS) sds_done<=1;
        end
    end
    pcie_pipe #(.LANES(1),.PIPE_WIDTH(W),.HANDSHAKE_ALL_RATES(1)) pipe_ctl(
        .clk,.rst_n,.target_gen(gen),.target_power(4'd0),.detect(1'b0),.tx_enable(enable),
        .phy_status(!rst_n || power_down!=power_q || (ack && ok)),.rx_status(3'd0),
        .pclk_change_ok(ok),.clock_request(change),.clock_switched(change),.pclk_change_ack(ack),
        .rate,.power_down,.ready(pipe_ready),.tx_elec_idle(idle),.tx_step(step),
        .tx_start_block(started),.tx_data_valid(tx_valid));
    pcie_tx_framer #(.LANES(1),.PIPE_WIDTH(W),.MAX_PAYLOAD(4096)) frame(
        .clk,.rst_n,.link_up(enable),.legacy(1'b0),.link_width(5'd1),
        .valid(offer),.is_dllp(1'b0),.packet,.dllp(32'd0),.dwords(11'd1028),.seq(12'd0),
        .lcrc(~crc),.ready,.sent_tlp,.step(stream_step),.pause_req,.block_offset,.paused,.data);
    pcie_phy_tx #(.LANES(1),.PIPE_WIDTH(W)) tx(
        .clk,.rst_n,.step,.state,.gen,.idle,.request,.force_exit,.reset_interval(1'b0),
        .in_stream(request==pcie_pkg::OS_DATA),.stop_stream,.stream_paused(paused),
        .link_id(8'd0),.n_fts(8'd20),.rates(8'h3e),.control(8'd0),.pad_link(1'b0),.pad_lane(1'b0),
        .lane_id(8'd0),.eq(31'd0),.margin(15'd0),.test_preset(4'd0),.pattern_status(8'd0),
        .jitter(1'b0),.loop_noise(1'b0),.modified(1'b0),.sos(1'b0),.seed_index(3'd0),
        .disable_scramble(1'b0),.precode(gen==5),.stream_data(data),.stream_k({W/8{1'b0}}),
        .stream_step,.pause_req,.block_offset,.tx_header,.tx_data,.sent,.finished);

    int blocks, beats, accepted, retired, ts2_left, last_ts2;
    task automatic check_block(input logic [3:0] kind, input bit eds=0);
        logic [127:0] raw, pins;
        blocks++;
        for (int j=0;j<128/W;j++) begin
            @(posedge clk);
            if (beats==64) begin
                if ({tx_valid,started,step,finished,stream_step,paused}!==0)
                    $fatal(1,"PIPE gap before block %0d",blocks);
                beats=0; @(posedge clk);
            end
            beats++;
            if ({tx_valid,step,started,finished,sent}!=={2'b11,j==0,j==128/W-1,kind} ||
                tx_header!==(j==0 ? (kind==OS_DATA ? HDR_DATA : HDR_OS) : 0))
                $fatal(1,"Gen%0d block %0d word %0d sent=%h finished=%b expected=%h",gen,blocks,j,sent,finished,kind);
            pins[W*j+:W]=tx_data;
            raw[W*j+:W]=data;
            if (paused!==(eds && j==128/W-1)) $fatal(1,"pause at %0d",blocks);
            if (sent_tlp) retired++;
            if (finished && sent==OS_TS2) begin ts2_left--; last_ts2=blocks; end
            if (ready && offer) begin accepted++; offer<=0; end
        end
        case (kind)
            OS_SKP,OS_CTL: if (pins[95:0]!=={12{skp_id(gen)}} ||
                                  pins[103:96]!==(kind==OS_CTL ? SKP_CTL : SKP_END))
                $fatal(1,"Gen%0d block %0d expected SKP kind %0d, got %h",gen,blocks,kind,pins);
            OS_TS1,OS_TS2: if (pins[7:0]!==(kind==OS_TS1 ? TS1 : TS2)) $fatal(1,"TS %0d",blocks);
            OS_EIEOS: if (pins!==exit_pattern(gen)) $fatal(1,"EIEOS");
            OS_SDS: if (pins!==sds_pattern(gen)) $fatal(1,"SDS");
            OS_DATA: if (eds && raw[127:96]!==EDS_TOKEN) $fatal(1,"EDS");
        endcase
        @(negedge clk);
    endtask

    initial begin
        packet[127:0]=request_header(MWR,64'h1_00000000,0,0,0,0,1024,15,15);
        crc=seq_crc(0);
        for (int i=0;i<4112;i++) crc=crc_byte(crc,packet[8*i+:8]);
        for (int g=3;g<=5;g++) for (int last=371;last<=373;last++) begin
            gen=g; rst_n=0; enable=0; state=L0;
            blocks=0; beats=0; accepted=0; retired=0;
            repeat(3) @(negedge clk); rst_n=1;
            do @(negedge clk); while (!pipe_ready);
            enable=1;
            repeat(82) check_block(OS_DATA);
            offer=1;
            repeat(257) check_block(OS_DATA);
            state=RC_EXIT; stop_stream=1;
            check_block(OS_DATA,1);
            if (accepted!=1 || retired!=1) $fatal(1,"write handshake");
            state=RC_LOCK; stop_stream=0; force_exit=1;
            check_block(OS_EIEOS); force_exit=0;
            if (g==5) check_block(OS_EIEOS);
            repeat(10) check_block(OS_TS1);
            state=RC_CONFIG; ts2_left=last-blocks;
            while (ts2_left!=0) check_block(blocks==372 ? OS_SKP : OS_TS2);
            if (last_ts2!=(last==373 ? 374 : last)) $fatal(1,"TS2 handoff at %0d",last_ts2);
            state=RC_IDLE;
            if (last==372) check_block(OS_SKP);
            if (g>=4) check_block(OS_CTL);
            check_block(OS_SDS);
            if (last==371) begin
                // The interval ends during Control SKP or SDS.
                check_block(OS_DATA,1); check_block(OS_SKP);
            end
            repeat (2) check_block(OS_DATA);
            state=L0;
            while (blocks<744) check_block(OS_DATA);
            check_block(OS_DATA,1);
            check_block(g>=4 && last==371 ? OS_CTL : OS_SKP);
            check_block(OS_DATA);
            $display("PASS Gen%0d x1 W%0d TS2 target %0d finished %0d, Recovery preamble and next SKP",g,W,last,last_ts2);
        end
        $finish;
    end
    initial #2000000 $fatal(1,"timeout");
endmodule
