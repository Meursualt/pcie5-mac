// A test instrument requests Loopback Slave before lane enumeration.
// Exercise the Original PIPE bypass control, not a decoded-data echo.
module tb_loopback #(parameter int G=3, N=1, TEST_LANE=0, ENTRY_KHZ=0, CLK_ACK_DELAY=0,
                     parameter bit EQ=0, ROOT=0, FAST=0, NOISE=0, PHASE1_ONLY=0, MIXED=0, EXIT_GAP=0);
    timeunit 1ps;
    timeprecision 1ps;
    import pcie_pkg::*;
    localparam logic [N-1:0] SELECTED=N'(1)<<TEST_LANE;
    bit clk, rst_n, wake, inject, first;
    bit [31:0] word;
    bit [3:0] keys;
    wire [5:0] state;
    wire [2:0] gen;
    wire [3*N-1:0] rx_status;
    wire [3:0] rate, power;
    wire [4:0] pclk_rate;
    wire [N-1:0] tx_idle, detect_loop, phy_status, change_ok, change_ack;
    wire [N-1:0] tx_data_valid, tx_start_block, eval_req, align;
    wire [2*N-1:0] tx_header;
    wire [32*N-1:0] tx_data;
    wire clock_request, link_up;
    wire [N*18-1:0] tx_deemph;
    bit switched;
    int half_ps=ENTRY_KHZ!=0 ? 500000000/ENTRY_KHZ : 5, new_edges;
    always begin
        #(half_ps) clk=1; #(half_ps) clk=0;
        // Change at the falling edge. Wait CLK_ACK_DELAY new rising edges
        // before presenting the stable-clock indication to the controller.
        if (ENTRY_KHZ!=0) begin
            switched=clock_request && new_edges>=CLK_ACK_DELAY;
            if (clock_request) begin
                half_ps=500000000/(62500<<pclk_rate);
                new_edges++;
            end else new_edges=0;
        end
    end
    if (ENTRY_KHZ==0) always @(posedge clk) switched<=clock_request;
    pipe_channel #(.N(N)) channel(.clk,.rst_n,.wake,.present({N{1'b1}}),.local_rate(rate),
        .local_power(power),.remote_rate(4'd0),.remote_power(4'd2),.detect(detect_loop),
        .tx_idle({N{1'b1}}),.tx_valid({N{1'b0}}),.tx_start({N{1'b0}}),.eval_req({N{1'b0}}),
        .pclk_change_ack(change_ack),.pclk_rate,.pclk_change_ok(change_ok),
        .tx_data({N{32'd0}}),.tx_k({N{4'd0}}),.tx_header({N{2'd0}}),.phy_status,.rx_status);

    wire training=(state>=POLL_ACTIVE && state<=CFG_WIDTH_START) ||
                  state==LB_ENTRY || (state>=EQ0 && state<=EQ3);
    wire active=state==LB_ACTIVE;
    wire legacy=gen<3;
    bit [1:0] index;
    bit [1:0] exits;
    bit [6:0] pipe_beat;
    bit [3:0] eq_seen, ec0_count;
    wire step=training && power==0 && (gen==1 && (ENTRY_KHZ!=0 || EXIT_GAP && G==1) ? tx_data_valid[TEST_LANE] : legacy || pipe_beat!=64);
    wire send_exit=!legacy && exits<(gen==5 ? 2 : 1);
    wire [3:0] kind=send_exit ? OS_EIEOS : state==POLL_CONFIG ? OS_TS2 : OS_TS1;
    // Keep the other lanes in normal training. A single enhanced TS1
    // interleaved with ordinary loopback requests must not select a lane.
    bit [3:0] offers;
    wire enhanced=EQ && (!MIXED || offers[0] || offers>=6);
    wire [7:0] ctrl=state==CFG_WIDTH_START ? {1'b0,enhanced,NOISE,FAST,4'h4} :
                      state==LB_ENTRY ? 8'h04 : 0;
    wire [1:0] ec=state==EQ0 ? 1 : state==EQ1 ? (ROOT ? 1 : PHASE1_ONLY ? 0 : 2) : state==EQ2 ? (ROOT ? 3 : 2) :
                  state==EQ3 ? (ROOT ? 3 : 0) : state==LB_ENTRY && !EQ ? (ROOT ? 2 : 3) : 0;
    wire [3:0] preset=state==LB_ENTRY ? 8 : 4;
    wire [30:0] eq_fields=legacy ? 31'hb8 : {23'b0,1'b1,preset,1'b0,ec};
    wire [127:0] symbols;
    wire [15:0] symbol_k;
    wire [31:0] physical;
    wire [3:0] train_k=symbol_k[4*index+:4];
    // 4.2.6.10.1. Alternate both numbers on adjacent Loopback.Entry
    // TS1s while keeping the scrambling seed tied to the physical lane.
    wire alternate=state==LB_ENTRY && pipe_beat[2];
    wire padded=legacy || (ROOT && alternate);
    pcie_os_tx master(.gen,.kind,.link_id(8'(alternate)),
        .lane_id(8'(TEST_LANE)^8'(alternate)),.n_fts(8'd24),
        .rates({1'b0,1'b1,rate_mask(3'(G)),1'b0}),.control(ctrl),.eq(eq_fields),
        .pad_link(padded),.pad_lane(padded),.lfsr(23'd0),.parity(1'b0),.after_data(1'b0),
        .margin(15'd0),.symbols,.data_k(symbol_k));
    pcie_lane_codec codec(.shortened('0),.clear_parity(1'b0),.clk,.rst_n,.idle(!training),.step,.gen,.seed_index(3'(TEST_LANE)),
        .disable_scramble(1'b0),.precode(1'b0),.start_block(index==0),
        .header(pcie_pkg::HDR_OS),.data_k(train_k),.data_in(symbols[32*index+:32]),
        .controls({train_k,symbols[32*index+:32]}),.data_out(physical));
    always @(posedge clk) begin
        if (!training) begin index<=0; exits<=0; pipe_beat<=0; end
        else begin
            pipe_beat<=pipe_beat==64 ? 0 : pipe_beat+1'b1;
            if (step) begin
                index<=index+1'b1;
                if (send_exit && index==3) exits<=exits+1'b1;
            end
        end
        if (state==CFG_WIDTH_START && step && index==1 && offers<8) offers<=offers+1'b1;
        if (MIXED && state==LB_EIOS && offers<7) $fatal(1,"single enhanced TS1 selected the lane");
        if (state>=EQ0 && state<=EQ3) eq_seen[state-EQ0]<=1;
        // Sample the qualified run at each opportunity to end the phase.
        if (state==(PHASE1_ONLY ? EQ1 : EQ3) && dut.training.sent_ts &&
            !dut.ts2[TEST_LANE] && dut.last_ts[80*TEST_LANE+48+:2]==0)
            ec0_count<=dut.run[4*TEST_LANE+:4];
    end
    wire mixed=MIXED && state==CFG_WIDTH_START;
    wire [N*32-1:0] rx_words;
    for (genvar i=0;i<N;i++)
        assign rx_words[i*32+:32]=active ? word :
            mixed && i!=TEST_LANE && index==1 ? physical & 32'hffff00ff : physical;
    wire [N-1:0] valid_lanes=state==POLL_ACTIVE || state==POLL_CONFIG || mixed ? '1 :
                              (training || active ? SELECTED : 0);
    pcie_phy #(.LANES(N),.ROOT_PORT(ROOT),.PCLK_GEN1_KHZ(EXIT_GAP && G==1 ? 250000 : ENTRY_KHZ)) dut(
        .clk,.rst_n,.enable(1'b1),.presets_ready({N{1'b1}}),.target_speed(3'd5),.retrain(1'b0),.link_disable(1'b0),
        .hot_reset(1'b0),.dl_active(1'b0),.received_dllp(1'b0),.recovery_req(1'b0),.disable_bypass(1'b0),
        .auto_speed_disable(1'b0),.extended_sync(1'b0),.force_eq(1'b0),.select_deemphasis(1'b0),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'd0),.tx_margin(3'd0),.enter_sleep(1'b0),.enter_l2(1'b0),
        .wake_link(1'b0),.phy_status,.rx_valid(valid_lanes),.rx_data_valid({N{active ? inject : step}}),
        .rx_start_block({N{!legacy && (active ? first : index==0)}}),
        .rx_elec_idle({N{!(wake || training || active)}}),.pclk_change_ok(change_ok),
        .clock_switched(switched),.clock_request,.pclk_change_ack(change_ack),
        .rx_header({N{2'b01}}),.rx_status,.rx_data(rx_words),.rx_k({N{active ? keys : train_k}}),
        .tx_detect_rx(detect_loop),.tx_elec_idle(tx_idle),.rate,.power_down(power),.pclk_rate,
        .tx_data,.tx_header,.tx_data_valid,.tx_start_block,
        .framing_lane({N{1'b0}}),.framing_error(1'b0),
        .tx_deemph,.eval_req,.eval_done(eval_req),.eval_good({N{1'b1}}),.tx_margin_cmd({N{15'h4e38}}),
        .data_in({N{32'b0}}),.k_in({N{4'd0}}),.stream_paused(1'b0),.block_align_control(align),.state,.gen,.link_up);
    for (genvar i=0;i<N;i++) if (i!=TEST_LANE) begin : other_lane
        int words;
        always @(posedge clk) if (active && !tx_idle[i] && tx_data_valid[i]) begin
            if (!NOISE || tx_start_block[i]!==(words%4==0)) $fatal(1,"noise block phase");
            if (words%4==0 && tx_header[2*i+:2]!=(words<8 ? 1 : 2)) $fatal(1,"noise header");
            if (words<8 && tx_data[32*i+:32]!=={32{words[0]}}) $fatal(1,"noise EIEOS");
            words++;
        end
        always @(posedge clk) if (state==LB_EXIT && NOISE && words<12) $fatal(1,"missing noise");
    end
    int cycles, idle_start, entry_sets;
    time entry_idle=0;
    bit checked_entry;
    always @(posedge clk) begin
        cycles++;
        if (cycles>4400000) $fatal(1,"loop timeout state=%0d gen=%0d run=%d",state,gen,dut.run);
        if (state==LB_ENTRY && !legacy && !send_exit && step && index==3) begin
            entry_sets++;
            if (entry_sets>6) $fatal(1,"changing Link/Lane numbers held Loopback.Entry");
        end
        if (active && (detect_loop!=SELECTED || tx_idle[TEST_LANE] || align || link_up)) $fatal(1,"PHY loopback controls");
        if (state==LB_EXIT) begin
            if (!idle_start && !tx_data_valid[TEST_LANE]) begin
                if (detect_loop!==SELECTED || tx_idle[TEST_LANE]) $fatal(1,"early loop release");
            end else begin
                if (detect_loop || !(&tx_idle)) $fatal(1,"loop exit controls");
                if (!idle_start) idle_start=cycles;
            end
        end
        if (state==LB_CHANGE && tx_data_valid[TEST_LANE]) begin
            if (!(&tx_idle)) $fatal(1,"speed change while driving");
            if (entry_idle==0) entry_idle=$time;
        end
        if (ENTRY_KHZ!=0 && entry_idle!=0 && !tx_idle[TEST_LANE]) begin
            $display("Gen1 %0d kHz to Gen%0d %0d kHz, Ack delay %0d: PIPE idle %0d ps",ENTRY_KHZ,gen,62500<<pclk_rate,CLK_ACK_DELAY,$time-entry_idle);
            if (half_ps*(62500<<pclk_rate)!=500000000 || !tx_data_valid[TEST_LANE] ||
                gen!=G || $time-entry_idle<2032000000 ||
                $time-entry_idle>3000000000) $fatal(1,"Loopback.Entry idle duration");
            if (G>=3 && (!tx_start_block[TEST_LANE] || tx_header[2*TEST_LANE+:2]!==HDR_OS ||
                          tx_data[32*TEST_LANE+:32]!==32'(exit_pattern(gen))))
                $fatal(1,"missing first EIEOS");
            checked_entry=1; entry_idle=0;
        end
    end
    task automatic eios(input bit corrupt, partial);
        for (int j=0;j<(G<3 || partial ? 1 : 4);j++) begin
            if (!active) $fatal(1,"early exit");
            first=j==0; inject=1;
            word=G<3 ? (corrupt ? 32'h007c00bc : 32'h7c007cbc) :
                  (corrupt && j==2 ? 32'h66676666 : 32'h66666666);
            keys=G<3 ? 4'hb : 0;
            @(negedge clk);
        end
    endtask
    initial begin
        repeat(4) @(negedge clk); rst_n=1; wake=1;
        repeat(8) @(negedge clk); wake=0;
        wait(active); @(negedge clk);
        if (gen!=G || (G>=2 && cycles<127000*(1<<(G-1)))) $fatal(1,"loop speed or delay");
        if (G>=3 && !FAST && entry_sets<2) $fatal(1,"missing TS1 pair");
        if (dut.eq_status!==0) $fatal(1,"loopback changed link equalization status");
        if (EQ && eq_seen!==(ROOT ? 4'he : PHASE1_ONLY ? 4'h3 : 4'hf))
            $fatal(1,"loop equalization %h",eq_seen);
        if (EQ && !ROOT && ec0_count!==(PHASE1_ONLY ? 8 : 2))
            $fatal(1,"phase %0d ended with %0d consecutive EC=00",PHASE1_ONLY ? 1 : 3,ec0_count);
        if (!EQ && !FAST && G>=3 && tx_deemph[18*TEST_LANE+:18]!=={6'd5,6'd30,6'd5}) $fatal(1,"loop preset");
        if (G==2 && tx_deemph[18*TEST_LANE+:18]!=1) $fatal(1,"loop de-emphasis");
        if (ENTRY_KHZ!=0) begin
            if (!checked_entry) $fatal(1,"missed entry idle interval");
            if (!EXIT_GAP) begin
                $display("PASS Loopback.Entry speed change to active");
                $finish;
            end
        end
        if (EXIT_GAP && G>=3) begin
            // The 25 injected words finish on Tx beat 64, just before the header gap.
            while (tx_data_valid[TEST_LANE]) @(negedge clk);
            repeat(40) @(negedge clk);
        end else repeat(NOISE ? 100 : 12) @(negedge clk);
        if (G>1) begin
            eios(0,0); eios(0,0); eios(1,0);
            if (G==2) begin
                // A stray COM must not consume the start of the next EIOS.
                word={COM,24'b0}; keys=4'b1000;
                @(negedge clk);
            end
            repeat(3) eios(0,0);
        end
        // Gen1 at 250 MHz leaves three throttled cycles after this EIOS.
        if (G==1) while (!tx_data_valid[TEST_LANE]) @(negedge clk);
        eios(0,1); inject=0;
        if (state!=LB_EXIT) $fatal(1,"missed EIOS");
        if (EXIT_GAP && tx_data_valid[TEST_LANE]) $fatal(1,"missed exit gap");

        wait(state==DET_QUIET);
        if (!idle_start || cycles-idle_start<127000*(1<<pclk_rate) ||
            cycles-idle_start>127001*(1<<pclk_rate)) $fatal(1,"loop idle duration %0d",cycles-idle_start);
        $display("PASS loopback Gen%0d x%0d lane=%0d ROOT=%b fast=%b EQ=%b noise=%b offers=%0d entry=%0d EC=00 count=%0d PIPE bypass, EIOS and %0d idle clocks",G,N,TEST_LANE,ROOT,FAST,EQ,NOISE,offers,entry_sets,ec0_count,cycles-idle_start);
        $finish;
    end
endmodule
