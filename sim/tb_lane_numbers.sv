// Drive the LTSSM from Detect through L0. All lanes detect a partner,
// but only selected lanes receive usable TS1s during numbering.
module tb_lane_numbers #(parameter int N=8, parameter bit ROOT=0, RESET_GAPS=0, parameter int DISABLE_TEST=0);
    import pcie_pkg::*;
    localparam logic [7:0] LINK=ROOT ? 8'd3 : 8'd53;
    localparam logic [N-1:0] ALL='1;
    bit clk, rst_n, directed_reset;
    bit [N-1:0] reset_request, disable_request, skip, eios, electrical_idle;
    wire [7:0] control;
    bit [N-1:0] seen, second, unlinked, unnumbered, foreign_id;
    bit [8*N-1:0] numbers;
    bit [3:0] copies;
    bit [1:0] beat;
    wire [5:0] state;
    wire [3:0] request, lane_base;
    wire [4:0] link_width;
    wire [7:0] link_id;
    wire [N-1:0] active, tx_enable, pad_link, pad_lane, rx_termination;
    wire [8*N-1:0] lane_id;
    wire [80*N-1:0] last_ts;
    wire [4*N-1:0] run, os_kind;
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire [N-1:0] ts2=polling ? {N{state==POLL_CONFIG}} : second;
    wire detect, link_up, reversed;
    wire finished=|tx_enable && (beat==3 || request==OS_DATA);
    int scenarios, reduced;
    always #5 clk=!clk;
    always @(posedge clk) beat<=!tx_enable || finished ? 0 : beat+1'b1;
    for (genvar i=0;i<N;i++) begin : partner
        assign last_ts[80*i+:80]={38'd0,disable_request[i],reset_request[i],8'd2,8'd32,numbers[8*i+:8],LINK+8'(foreign_id[i]),COM};
        assign run[4*i+:4]=polling ? 8 : seen[i] ? copies : 0;
        assign os_kind[4*i+:4]=eios[i] ? OS_EIOS : skip[i] ? OS_SKP : ts2[i] ? OS_TS2 : OS_TS1;
    end
    wire stop_stream;
    pcie_ltssm #(.LANES(N),.MAX_GEN(1),.ROOT_PORT(ROOT),.LINK_NUMBER(3)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed(3'd1),.retrain(1'b0),.link_disable(1'b0),
        .hot_reset(directed_reset),.dl_active(link_up),.recovery_req(1'b0),.received_dllp(1'b0),
        .disable_bypass(1'b1),.auto_speed_disable(1'b0),.extended_sync(1'b0),
        .force_eq(1'b0),.select_deemphasis(1'b0),.enter_compliance(1'b0),
        .modified_compliance(1'b0),.compliance_sos(1'b0),.compliance_preset(4'd0),
        .tx_margin(3'd0),.loop_end({N{1'b0}}),.pm_rx_pending(1'b0),.framing_error(1'b0),
            .enter_sleep(1'b0),.enter_l2(1'b0),
        .wake_link(1'b0),.clock_request(1'b0),.target_pclk(5'd0),
        .pclk_rate(5'd0),.gen(3'd1),.at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready(1'b1),
        .detect_done(detect),.detected(ALL),.rx_elec_idle(electrical_idle),.rx_valid(~electrical_idle),
        .os_valid(polling ? ALL : seen),.disable_pair({N{1'b0}}),.inverted(~ALL),.ts2,.os_kind,.os_tail({4*N{1'b0}}),
        .link_pad(polling ? ALL : unlinked),.lane_pad(polling ? ALL : unnumbered),
        .run,.idles(4'd8),.last_ts,.set_start(|tx_enable && beat==0),
        .finished,.stop_stream,.stream_paused(stop_stream),.packet_start(1'b1),
        .sent(request),.eq_accepted(ALL),.setting_error(~ALL),.state,.detect,.tx_enable,.rx_termination,
        .request,.control,.link_up,.active,.link_width,.lane_base,.lane_id,.link_id,.pad_link,.pad_lane,.reversed);

    task automatic expect_state(input logic [5:0] goal, input int limit=128);
        for (int i=0;i<limit && state!=goal;i++) @(negedge clk);
        if (state!=goal) $fatal(1,"RP%0d mask %h expected %d got %d",ROOT,seen,goal,state);
    endtask

    task automatic start(input bit [N-1:0] offer, foreign_mask);
        rst_n=0; copies=0; seen=0; second=0;
        unlinked=ALL; unnumbered=ALL; foreign_id=0; numbers=0;
        repeat(2) @(negedge clk);
        if (rx_termination!=='0) $fatal(1,"reset termination");
        rst_n=1; @(negedge clk);
        if (state!=DET_QUIET || rx_termination!==ALL) $fatal(1,"Detect before termination");
        expect_state(DET_ACTIVE);
        expect_state(CFG_WIDTH_START,4400);
        seen=offer; unlinked=~offer; foreign_id=foreign_mask; copies=1;
        repeat(8) @(negedge clk);
        if (state!=CFG_WIDTH_START) $fatal(1,"one TS1 was sufficient");
        copies=2; expect_state(CFG_WIDTH_ACCEPT);
        if (link_id!==LINK) $fatal(1,"selected Link number");
        if (!ROOT) begin
            copies=0;
            repeat(6) begin
                @(negedge clk);
                if (pad_link!==(~offer | foreign_mask) || pad_lane!==ALL)
                    $fatal(1,"lost Link echo or selected foreign Link");
            end
            copies=2;
        end
    endtask

    task automatic negotiate(input bit [N-1:0] mask, input bit reverse_order);
        int highest, base, width, number;
        bit [N-1:0] want, group_mask;
        // Independent enumeration of every interval that includes an end
        // of the received numbering. Prefer the lowest base on ties.
        highest=0;
        for (int i=0;i<N;i++) if (mask[i]) begin
            number=reverse_order ? N-1-i : i;
            if (number>highest) highest=number;
        end
        for (int w=1;w<=N && w<=highest+1;w*=2)
            for (int i=N-w;i>=0;i--) begin
                group_mask=N'(((1<<w)-1)<<i);
                if ((mask & group_mask)==group_mask && (group_mask[reverse_order ? N-1 : 0] ||
                    group_mask[reverse_order ? N-1-highest : highest])) begin
                    want=group_mask; base=i; width=w;
                end
            end
        start(ROOT ? mask : ALL,0);
        if (ROOT) begin
            // Alternate quiescent missing lanes and late Polling TS2.
            if (mask[0]) begin seen=ALL; second=~mask; end
            expect_state(CFG_LANE_WAIT);
            if (active!==ALL || |pad_lane) $fatal(1,"silent lane split initial numbering %h",mask);
            repeat(8) @(negedge clk);
            if (state!=CFG_LANE_WAIT) $fatal(1,"unchanged Lane PAD left Wait");
        end
        seen=mask; second=0; unlinked=~mask; unnumbered=~mask;
        for (int i=0;i<N;i++) numbers[8*i+:8]=reverse_order ? 8'(N-1-i) : 8'(i);
        if (ROOT) begin
            expect_state(CFG_LANE_ACCEPT);
            if (mask!=ALL) begin
                expect_state(CFG_LANE_WAIT);
                if (base>0) begin
                    repeat(8) @(negedge clk);
                    if (state!=CFG_LANE_WAIT) $fatal(1,"reused earlier Wait snapshot");
                end
            end
        end else begin
            if (N>=4) begin
                // A delayed assignment reaches alternate lanes one TS
                // before the rest. The first partial pair must not win.
                seen=0; repeat(80) @(negedge clk);
                seen=mask & N'(16'h5555); repeat(4) @(negedge clk);
                if (state!=CFG_WIDTH_ACCEPT) $fatal(1,"late numbers cut the width");
                seen=mask;
            end
            expect_state(CFG_LANE_WAIT);
            repeat(8) @(negedge clk);
            if (state!=CFG_LANE_WAIT) $fatal(1,"unchanged TS1 numbers left Wait");
        end
        if (active!==want || lane_base!==4'(base) || link_width!==5'(width) ||
            pad_lane!==~want || pad_link!==~want || reversed!==(reverse_order && width>1))
            $fatal(1,"RP%0d mask %h reverse %0d wanted %h got %h",ROOT,mask,reverse_order,want,active);
        for (int i=base;i<base+width;i++) begin
            number=reverse_order ? width-1-(i-base) : i-base;
            if (lane_id[8*i+:8]!==8'(number)) $fatal(1,"lane %0d expected %0d",i,number);
            numbers[8*i+:8]=8'(number);
        end
        seen=want; unlinked=~want; unnumbered=~want;
        second=ROOT ? 0 : want;
        expect_state(CFG_COMPLETE);
        if (rx_termination!==ALL) $fatal(1,"early removal of termination");
        second=want; copies=8;
        expect_state(CFG_IDLE);
        if (rx_termination!==(ROOT ? ALL : want)) $fatal(1,"unused lane termination");
        seen=0; expect_state(L0);
        if (!link_up || active!==want || tx_enable!==want) $fatal(1,"changed width at L0");
        scenarios++;
        if (width<N) reduced++;
    endtask

    task automatic withdraw(input logic [5:0] point);
        start(ALL,ROOT ? 0 : ALL-1'b1);
        if (point!=CFG_WIDTH_ACCEPT) begin
            foreign_id=0;
            for (int i=0;i<N;i++) numbers[8*i+:8]=8'(i);
            if (!ROOT) unnumbered=0;
            expect_state(CFG_LANE_WAIT);
            if (!ROOT && active!=1) $fatal(1,"foreign lanes were assigned");
            if (point==CFG_LANE_ACCEPT) begin
                second=ROOT ? 0 : ALL;
                unnumbered=0; expect_state(CFG_LANE_ACCEPT);
            end
        end
        unlinked=ALL; unnumbered=ALL; foreign_id=0; second=0;
        expect_state(DET_QUIET);
    endtask

    // The watcher preserves the TS1 pair across SKP. Other lanes
    // still carry training sets, but none of them requests a reset.
    task automatic hot_reset_gap;
        negotiate(ALL,N>1);
        seen=ALL; second=0; copies=8;
        expect_state(RC_CONFIG);
        second=ALL; expect_state(RC_IDLE);
        second=0; copies=2; reset_request=N'(1)<<(N-1);
        expect_state(HOT_RESET);
        if (link_up) $fatal(1,"Endpoint LinkUp during Hot Reset");
        // Keep renewing beyond the 2 ms timeout. Then substitute SKP
        // only on the reset Lane, retaining its most recent TS1 and run.
        repeat(127016) @(negedge clk);
        if (state!=HOT_RESET) $fatal(1,"ignored fresh Hot Reset pairs");
        skip=reset_request;
        @(negedge clk); // watcher presents the last pair
        repeat(127000) @(negedge clk);
        if (state!=HOT_RESET) $fatal(1,"Hot Reset ended before 2 ms");
        expect_state(DET_QUIET,8); // finish TS1 and EIOS
        $display("PASS Hot Reset x%0d: 2 ms from final matching TS1 pair across SKP",N);
    endtask

    task automatic initiate_reset(input bit respond);
        negotiate(ALL,0);
        directed_reset=1; seen=ALL; second=0; copies=8;
        expect_state(RC_CONFIG);
        second=ALL; expect_state(HOT_RESET);
        if (link_up) $fatal(1,"RP LinkUp during Hot Reset");
        // Release the local directive early. Bad replies must still wait
        // for confirmation, including a pair with the wrong Lane number.
        if (respond) directed_reset=0;
        second=0; copies=1; reset_request=N'(1)<<(N-1);
        repeat(8) @(negedge clk);
        if (state!=HOT_RESET || link_up) $fatal(1,"single TS1 accepted");
        copies=2; foreign_id=reset_request;
        repeat(12) @(negedge clk);
        if (state!=HOT_RESET || link_up) $fatal(1,"foreign Link accepted");
        if (respond) begin
            foreign_id=0; numbers[8*N-1-:8]=8'(N);
            repeat(8) @(negedge clk);
            if (state!=HOT_RESET || link_up) $fatal(1,"foreign Lane accepted");
            numbers[8*N-1-:8]=8'(N-1);
        end else begin
            repeat(127000-20) @(negedge clk);
            if (state!=HOT_RESET || link_up) $fatal(1,"short RP Hot Reset wait");
        end
        expect_state(DET_QUIET,8);
        if (link_up) $fatal(1,"RP Detect with LinkUp");
        directed_reset=0; reset_request=0;
    endtask

    // Base 5.0 4.2.6.9. Receive EIOS during TS1, at the timeout
    // boundary, or never. Only one physical lane sees Electrical Idle.
    task automatic disable_link;
        int elapsed, ts_count, idle_sets;
        bit [N-1:0] pin;
        pin=N'(1)<<(N-1);
        negotiate(ALL,N>1);
        seen=ALL; second=0; copies=8;
        expect_state(RC_CONFIG);
        second=ALL; expect_state(RC_IDLE);
        second=0; copies=2; disable_request=pin;
        expect_state(DISABLED);
        if (link_up || rx_termination!==ALL) $fatal(1,"Disabled entry");
        seen=0; disable_request=0;
        elapsed=0; ts_count=0; idle_sets=0;
        while (|tx_enable && elapsed<160) begin
            if (finished) begin
                if (request==OS_TS1 && control[1] && !idle_sets) ts_count++;
                else if (request==OS_EIOS) idle_sets++;
                else $fatal(1,"Disabled sequence %h",request);
            end
            eios=(DISABLE_TEST==1 || DISABLE_TEST==4) && elapsed==6 ? pin : 0;
            if (DISABLE_TEST==4) electrical_idle=elapsed>=10 && elapsed<16 ? pin : 0;
            seen=eios;
            @(negedge clk); elapsed++;
        end
        if (ts_count<16 || ts_count>32 || idle_sets!=1 || |tx_enable)
            $fatal(1,"Disabled sent %0d TS1 and %0d EIOS",ts_count,idle_sets);
        if (DISABLE_TEST==2 || DISABLE_TEST==3)
            repeat(127000-elapsed) @(negedge clk);
        if (state!=DISABLED) $fatal(1,"left before EIOS timeout");
        if (DISABLE_TEST==5) begin
            electrical_idle=pin;
            repeat(3) @(negedge clk);
            eios=1; seen=eios; electrical_idle=0;
        end else if (DISABLE_TEST==1 || DISABLE_TEST==2) begin
            if (DISABLE_TEST==2) begin
                eios=pin; seen=pin; @(negedge clk); eios=0; seen=0;
                if (state!=DISABLED) $fatal(1,"discarded EIOS on timeout edge");
            end
            electrical_idle=pin;
            repeat(6) @(negedge clk);
            if (state!=DISABLED) $fatal(1,"no exit edge on any Lane");
            electrical_idle=0;
        end
        expect_state(DET_QUIET,1);
        $display("PASS Disabled x%0d: mode %0d, %0d TS1, EIOS, return to Detect",N,DISABLE_TEST,ts_count);
    endtask

    initial begin
        if (DISABLE_TEST!=0) begin disable_link(); $finish; end
        if (RESET_GAPS) begin
            if (ROOT) begin
                initiate_reset(1); initiate_reset(0);
                $display("PASS RP Hot Reset x%0d: one TS1, foreign Link/Lane, matching response, 2 ms timeout",N);
            end else hot_reset_gap();
            $finish;
        end
        for (int pattern=1;pattern<(1<<N);pattern++) begin
            negotiate(N'(pattern),0);
            if (!ROOT) negotiate(N'(pattern),1);
        end
        withdraw(CFG_WIDTH_ACCEPT);
        withdraw(CFG_LANE_WAIT);
        withdraw(CFG_LANE_ACCEPT);
        $display("PASS RP%0d x%0d: %0d negotiations, %0d reductions, matching IDs and PAD withdrawal",
                 ROOT,N,scenarios,reduced);
        $finish;
    end
endmodule
