// Exercise the actual run counters, including a final qualified TS2
// that arrives on the local sixteenth transmit boundary.
module tb_rate_history #(parameter int N=4, parameter bit ROOT=1, ENHANCED=0);
    import pcie_pkg::*;
    localparam int BASE=N/2;
    localparam logic [N-1:0] USED={N{1'b1}}<<BASE;
    bit clk, rst_n, recover, speed, renew, stagger;
    bit enable=1;
    bit [1:0] behavior=1;
    wire [1:0] enhanced_rx;
    bit [2:0] offer, tail, target_speed;
    bit [1:0] beat;
    int sets;
    wire [5:0] state;
    wire [7:0] rates;
    wire [2:0] target_gen;
    wire [3:0] request;
    wire detect, in_l0, link_up, clear_runs, stop_stream, hold_dllp, reversed;
    wire [N-1:0] active, tx_enable, os_valid, link_pad, lane_pad, ts2, disable_pair;
    wire [4*N-1:0] os_kind, run;
    wire [80*N-1:0] last_ts;
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire width_pad=state==CFG_WIDTH_START || (ROOT && state==CFG_WIDTH_ACCEPT);
    wire window=state==CFG_COMPLETE || state==RC_CONFIG;
    wire resize=ENHANCED && state==RC_CONFIG;
    wire second=(request==OS_TS2 && !resize) || (!ROOT && (state==CFG_LANE_WAIT || state==CFG_LANE_ACCEPT));
    wire finished=|tx_enable && (beat==3 || request==OS_DATA || request==OS_EIOS);
    // EP already saw TS2 in Lanenum.Accept. RP starts counting one
    // set later, as do both roles after entering Recovery.RcvrCfg.
    wire replace_at=sets>=((!ROOT && state==CFG_COMPLETE) ? 8 : 9);
    always #1 clk=!clk;
    always @(posedge clk) begin
        beat<=!tx_enable || finished ? 0 : beat+1'b1;
        if (!window) sets<=0;
        else if (finished) sets<=sets+1;
    end
    for (genvar i=0;i<N;i++) begin : lane
        wire pad=polling || resize || !USED[i];
        localparam logic [7:0] ID=ROOT ? 8'(i-BASE) : 8'(N-1-i);
        wire late=stagger && i==N-1;
        wire changed=window && !late && (renew ? replace_at : sets>=8);
        // Keep the advertised rate across Recovery. Only the injected
        // bad tail or replacement window changes what the receiver sees.
        wire [2:0] capability=changed ? tail : window || state==RC_LOCK ? offer : 1;
        wire [7:0] field={speed && (state==RC_LOCK || state==RC_CONFIG),1'b0,rate_mask(capability),1'b0};
        wire [79:0] ts={{4{second ? TS2_ID : TS1_ID}},behavior,6'b0,field,8'd32,ID,8'd0,COM};
        // Delay one Lane until the other has seen its bad ninth set.
        wire send=late ? sets>=12 : renew || sets<=8;
        wire train=request==OS_TS1 || request==OS_TS2;
        assign os_valid[i]=state==RC_WAIT || (train && beat==2 && (!window || send));
        assign os_kind[4*i+:4]=state==RC_WAIT ? OS_EIOS : second ? OS_TS2 : OS_TS1;
        pcie_ts_watch watch(
            .clk,.rst_n,.clear(clear_runs),.legacy(1'b1),.check_retimers(1'b1),.state,
            .os_valid(os_valid[i]),.inverted(1'b0),.pad_link(pad),.pad_lane(pad || width_pad),
            .os_kind(os_kind[4*i+:4]),.ts,.keep(4'b0),.run(run[4*i+:4]),.ts2(ts2[i]),
            .link_pad(link_pad[i]),.lane_pad(lane_pad[i]),.disable_pair(disable_pair[i]),
            .last(last_ts[80*i+:80]));
    end
    pcie_ltssm #(.LANES(N),.ROOT_PORT(ROOT)) dut(
        .clk,.rst_n,.enable,.target_speed,.retrain(ROOT && speed && recover),
        .link_disable(1'b0),.hot_reset(1'b0),.dl_active(link_up),.recovery_req(recover),
        .received_dllp(1'b0),.disable_bypass(1'b0),.auto_speed_disable(1'b1),.extended_sync(1'b0),
        .force_eq(1'b0),.select_deemphasis(1'b0),.enter_compliance(1'b0),.modified_compliance(1'b0),
        .compliance_sos(1'b0),.compliance_preset(4'd0),.tx_margin(3'd0),.loop_end({N{1'b0}}),
        .pm_rx_pending(1'b0),.framing_error(1'b0),
        .enter_sleep(1'b0),.enter_l2(1'b0),.wake_link(1'b0),.pclk_rate(5'd0),.gen(3'd1),
        .clock_request(1'b0),.target_pclk(5'd0),.at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready(1'b1),.detect_done(detect),
        .detected({N{1'b1}}),.rx_elec_idle({N{1'b0}}),.rx_valid({N{1'b1}}),
        .os_valid,.inverted({N{1'b0}}),.ts2,.link_pad,.lane_pad,.disable_pair,.os_kind,
        .os_tail({4*N{1'b0}}),.run,.idles(4'd8),.last_ts,.set_start(|tx_enable && beat==0),
        .finished,.stream_paused(stop_stream),
        .packet_start(1'b0),.sent(request),.eq_accepted({N{1'b1}}),.setting_error({N{1'b0}}),
        .state,.target_gen,.detect,.tx_enable,.request,.rates,.hold_dllp,.link_up,.in_l0,
        .clear_runs,.stop_stream,.active,.reversed,.enhanced_rx);

    if (ENHANCED) begin : status
        wire [31:0] value;
        pcie_config #(.ROOT_PORT(ROOT),.LANES(N)) registers(
            .clk,.rst_n,.hot_reset(1'b0),.state,.link_up,.enhanced_rx,
            .write(1'b0),.addr(12'h1ac),.rdata(value),.tx_precode(1'b0),.eq_event(3'd0),.eq_status(12'd0));
        initial begin
            offer=5; tail=5; renew=1;
            repeat(3) @(negedge clk); rst_n=1;
            for (int code=0;code<3;code++) begin
                enable=1; behavior=code[1:0]; target_speed=5;
                wait(state==CFG_IDLE); @(negedge clk);
                target_speed=1;
                wait(in_l0); @(negedge clk);
                // The partner drives PAD TS1s to re-enter Configuration.
                // Symbol 5[7:6] is reserved while LinkUp stays asserted.
                behavior=code[1:0]^2'b10;
                recover=1; @(negedge clk); recover=0;
                wait(state==CFG_WIDTH_START);
                do begin
                    @(negedge clk);
                    if (!link_up || {value[10],value[7:6]}!=={code==2,code[1:0]} ||
                        dut.bypass!==(code!=0))
                        $fatal(1,"live Configuration code=%d state=%d 1ac=%h",code,state,value);
                end while (!in_l0);
                enable=0; @(negedge clk);
                if (link_up || {value[10],value[7:6]}!==0) $fatal(1,"DL_Down");
            end
            $display("PASS ROOT=%b: enhanced behavior through live Configuration, link loss and new negotiation",ROOT);
            $finish;
        end
    end

    int fastest;
    task automatic check_offer(input bit initial_cfg, input int a,b, input bit update_rate,skew);
        int expected;
        expected=update_rate ? b : a;
        offer=a; tail=b; renew=update_rate; stagger=skew;
        if (initial_cfg || expected>fastest) fastest=expected;
        if (initial_cfg) begin
            rst_n=0; target_speed=5;
            repeat(3) @(negedge clk); rst_n=1;
        end else begin
            recover=1; @(negedge clk); recover=0;
        end
        wait(state==(initial_cfg ? CFG_IDLE : RC_IDLE)); @(negedge clk);
        if (dut.best_gen!=expected || active!==USED || reversed!==(!ROOT && N>2) ||
            sets!=(skew ? 20 : initial_cfg && !ROOT ? 16 : 17))
            $fatal(1,"cfg=%b offered=%0d tail=%0d wanted=%0d got=%0d sets=%0d lanes=%h",
                initial_cfg,a,b,expected,dut.best_gen,sets,active);
        if (dut.fastest_seen!==fastest[2:0]) $fatal(1,"rate history");
        if (initial_cfg && (dut.bypass!=(expected==5) || hold_dllp!=(expected>=3)))
            $fatal(1,"initial capability");
        target_speed=1;
        wait(in_l0); @(negedge clk);
    endtask
    if (!ENHANCED) initial begin
        check_offer(1,1,5,0,0);
        check_offer(0,3,1,0,0);
        check_offer(0,1,5,0,0);
        check_offer(0,2,3,1,0);
        check_offer(1,5,1,0,N-BASE>1);
        check_offer(0,3,1,0,N-BASE>1);
        check_offer(1,3,5,1,0);
        check_offer(0,5,2,1,0);
        // Speed-change TS2 negotiation uses its own saved offer.
        speed=1; target_speed=2; offer=2; tail=1; renew=0;
        recover=1; @(negedge clk); recover=0;
        wait(state==RC_SPEED); @(negedge clk);
        if (target_gen!=2 || dut.best_gen!=2 || dut.fastest_seen!=5)
            $fatal(1,"negotiated rate or history");
        $display("PASS ROOT=%b active=%b: TS2 rate history, replacement, bypass and speed offer",ROOT,active);
        $finish;
    end
    initial #50000 $fatal(1,"stalled in state %0d sets=%0d",state,sets);
endmodule
