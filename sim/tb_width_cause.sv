// Base 5.0 4.2.6.3.3.1. Reduce a live Gen1 link by half.
// PIN=1 reverses the wiring. FAULT alters one received Symbol 4[6].
module tb_width_cause #(parameter bit [1:0] PAIR=2'b10, parameter int PIN=1,N=2,
                        parameter bit FAULT=0, INTERRUPT=0, LBMIE=0, EXCLUDED=0);
    import pcie_pkg::*;
    localparam int M=N/2, WATCH=PIN ? N-1 : M-1;
    localparam logic [N-1:0] MASK=((1<<M)-1)<<(PIN*M);
    localparam bit AUTO=FAULT ? !INTERRUPT : |PAIR;
    localparam logic [1:0] STATUS=AUTO ? 2'b10 : 2'b01, ENABLE=LBMIE ? 2'b01 : 2'b10;
    localparam bit EXPECT_IRQ=STATUS==ENABLE;
    bit clk, rst_n, resize, write, damaged, broken;
    bit [1:0] beat, received;
    bit [3:0] be;
    bit [31:0] wdata;
    wire [31:0] rdata;
    wire [5:0] state;
    wire [4:0] link_width;
    wire [3:0] request;
    wire [1:0] bw_event;
    wire [N-1:0] active, tx_enable, ts2, link_pad, lane_pad, disable_pair, valid;
    wire [4*N-1:0] run, kinds;
    wire [8*N-1:0] lane_id;
    wire [80*N-1:0] last_ts;
    wire clear_runs, detect, link_up, in_l0, stop_stream, irq;
    wire finished=|tx_enable && (beat==3 || request==OS_DATA);
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire offer=state==CFG_WIDTH_START || state==CFG_WIDTH_ACCEPT;
    wire numbering=state==CFG_LANE_WAIT || state==CFG_LANE_ACCEPT;
    wire pad_link=polling || state==RC_CONFIG;
    wire second=state==POLL_CONFIG || state==CFG_COMPLETE;
    wire [3:0] kind=second ? OS_TS2 : OS_TS1;
    wire final_width=numbering && link_width==M;
    wire auto_bit=resize && !FAULT && (state==CFG_LANE_ACCEPT && final_width ? PAIR[0] : PAIR[1]);
    wire flip=FAULT && final_width && state==CFG_LANE_WAIT && run[4*WATCH+:4]==1;
    wire corrupt=INTERRUPT && damaged && !broken;
    always #8 clk=!clk;
    always @(posedge clk) begin
        beat<=!tx_enable || finished ? 0 : beat+1'b1;
        if (resize && !EXPECT_IRQ && irq) $fatal(1,"masked bandwidth IRQ");
        if (numbering && valid[WATCH]) begin
            if (flip) damaged<=1;
            if (corrupt) broken<=1;
            else received<={received[0],auto_bit || flip};
        end
        if (|bw_event && (!link_up || damaged!=FAULT || broken!=INTERRUPT ||
            received!==(FAULT ? (INTERRUPT ? 2'b00 : 2'b10) : PAIR)))
            $fatal(1,"unexpected TS1 pair %b",received);
    end
    for (genvar j=0;j<N;j++) begin : peer
        localparam int i=PIN ? N-1-j : j;
        // A discarded lane can still receive PAD/PAD TS1s while the
        // surviving pair finishes agreeing on its new lane numbers.
        wire extra=EXCLUDED && j==M && final_width;
        assign valid[i]=beat==2 && (resize && (offer || numbering) ? j<M || extra : tx_enable[i]);
        assign kinds[4*i+:4]=i==WATCH && corrupt ? OS_BAD : kind;
        wire [7:0] number=pad_link || offer || extra ? PAD : lane_id[8*i+:8];
        wire [79:0] ts={24'b0,second ? TS2_ID : TS1_ID,8'b0,1'b0,extra || auto_bit || (i==WATCH && flip),6'd2,
                        8'd32,number,pad_link || extra ? PAD : 8'd0,COM};
        if (EXCLUDED && j==M) always @(posedge clk) if (|bw_event)
            if (active[i] || !last_ts[80*i+38] || run[4*i+:4]<2) $fatal(1,"missing excluded pair");
        pcie_ts_watch watch(
            .clk,.rst_n,.state,.clear(clear_runs),.legacy(1'b1),.check_retimers(1'b0),
            .os_valid(valid[i]),.inverted(1'b0),.pad_link(pad_link || extra),.pad_lane(pad_link || offer || extra),
            .os_kind(kinds[4*i+:4]),.ts,.keep(4'd0),.run(run[4*i+:4]),.ts2(ts2[i]),
            .link_pad(link_pad[i]),.lane_pad(lane_pad[i]),.disable_pair(disable_pair[i]),.last(last_ts[80*i+:80]));
    end
    pcie_ltssm #(.LANES(N),.ROOT_PORT(1),.MAX_GEN(1)) training(
        .clk,.rst_n,.enable(1'b1),.target_speed(3'd1),.retrain(1'b0),
        .link_disable(1'b0),.hot_reset(1'b0),.dl_active(link_up),
        .recovery_req(resize && link_width==N && in_l0),.received_dllp(1'b0),.disable_bypass(1'b0),
        .auto_speed_disable(1'b0),.extended_sync(1'b0),.force_eq(1'b0),.select_deemphasis(1'b0),
        .enter_compliance(1'b0),.modified_compliance(1'b0),.compliance_sos(1'b0),
        .compliance_preset(4'd0),.tx_margin(3'd0),.loop_end(N'(0)),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),
        .clock_request(1'b0),.target_pclk(5'd0),.pclk_rate(5'd0),.gen(3'd1),
        .at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready(1'b1),.detect_done(detect),.detected({N{1'b1}}),
        .rx_elec_idle(N'(0)),.rx_valid({N{1'b1}}),.os_valid(valid),.inverted(N'(0)),
        .ts2,.link_pad,.lane_pad,.disable_pair,.os_tail((4*N)'(0)),.os_kind(kinds),
        .run,.idles(4'd8),.last_ts,.set_start(|tx_enable && beat==0),.finished,.stop_stream,.clear_runs,
        .stream_paused(stop_stream),.packet_start(1'b1),.sent(request),
        .eq_accepted({N{1'b1}}),.setting_error(N'(0)),.state,.detect,.active,.link_width,
        .tx_enable,.lane_id,.link_up,.in_l0,.request,.bw_event);
    pcie_config #(.ROOT_PORT(1),.LANES(N),.MAX_GEN(1)) cfg(
        .clk,.rst_n,.hot_reset(1'b0),.state,.gen(3'd1),.link_width,
        .link_up,.dl_up(link_up),.dl_active(link_up),.legacy_irq(irq),
        .write,.addr(12'h070),.be,.wdata,.rdata,.eq_event(3'b0),.bw_event,.pme(1'b0));
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wait(in_l0);
        @(negedge clk);
        if (link_width!=N || |rdata[31:30]) $fatal(1,"initial negotiation");
        write=1; be=2; wdata={20'b0,ENABLE,10'b0};
        @(negedge clk); write=0; resize=1;
        wait(state==CFG_WIDTH_START);
        wait(in_l0); @(negedge clk);
        if (active!==MASK || link_width!=M || rdata[31:30]!==STATUS || irq!==EXPECT_IRQ)
            $fatal(1,"pair=%b active=%b status=%b irq=%b",received,active,rdata[31:30],irq);
        write=1; be=8; wdata={~STATUS,30'b0};
        @(negedge clk);
        if (rdata[31:30]!==STATUS || irq!==EXPECT_IRQ) $fatal(1,"other RW1C bit");
        wdata={STATUS,30'b0};
        @(negedge clk);
        if ({irq,rdata[31:30],rdata[11:10]}!=={3'b0,ENABLE}) $fatal(1,"RW1C");
        $display("PASS x%0d to x%0d pins %b, pair %b, break %b, enable %b, IRQ %b and RW1C",
                 N,M,active,received,broken,ENABLE,EXPECT_IRQ);
        $finish;
    end
    initial #500000 $fatal(1,"stalled state=%0d width=%0d",state,link_width);
endmodule
