// Configuration and Memory Reads share a PIPE clock that changes while
// both Tags are live. Drive either side of the unconfirmed interval.
module tb_clock_deadline #(parameter bit LATE=0, RETRY=0, parameter int G=2);
    timeunit 1ps;
    timeprecision 1ps;
    import pcie_tlp_pkg::*;
    bit clk, rst_n, req_valid, phy_status, pclk_change_ok, clock_switched;
    bit [2:0] target_gen=1, req_op;
    bit cpl_valid, timed_out, retired;
    wire clock_request, pclk_change_ack, ready, tick_us, cpl_tick_us;
    wire [4:0] timer_pclk, pclk_rate;
    wire req_ready, req_error, rsp_valid, cpl_timeout, transactions_pending, cpl_ready;
    wire [2:0] rsp_status;
    wire [1:0] tx_valid;
    bit [1:0] tx_ready=2'b10;
    wire [15:0] rsp_cookie;
    wire [2367:0] tx_tlp;
    bit [63:0] cfg_header;
    int half_ps=8000, cfg_ticks=0, sent_at=0;
    time started=0, cfg_started=0, retry_started=0;
    always begin #(half_ps) clk=1; #1; #(half_ps-1) clk=0; end

    pcie_pipe #(.LANES(1),.PCLK_GEN2_KHZ(250000)) pipe_ctl(
        .clk,.rst_n,.target_gen,.target_power(4'd0),.detect(1'b0),.tx_enable(1'b0),
        .rx_status(3'd0),.phy_status,.pclk_change_ok,.clock_switched,.clock_request,
        .pclk_change_ack,.timer_pclk,.pclk_rate,.ready);
    pcie_tick timer(.*);
    pcie_requester #(.ROOT_PORT(1),.TAGS(2)) requester(
        .clk,.rst_n,.tick_us,.cpl_tick_us,.dl_active(rst_n),.dl_up(rst_n),.bdf(16'd0),
        .bus_master(1'b1),.memory_enable(1'b1),.d3hot(1'b0),.timeout_disable(1'b0),
        .rcb_128(1'b1),.mps(3'd0),.mrrs(3'd0),.secondary_bus(8'd2),.subordinate_bus(8'd2),
        .mem_window(0),.pref_window(0),.pref_upper_base(0),.pref_upper_limit(0),
        .req_valid,.req_ready,.req_error,.req_target(16'h0200),.req_cookie(16'(req_op)),.req_op,
        .req_addr(64'd0),.req_len(11'd1),.req_first_be(4'hf),.req_last_be(4'h0),
        .tx_valid,.tx_ready,.tx_tlp,.cpl_valid,.cpl_ready,.cpl_len(RETRY ? 11'd3 : 11'd4),
        .cpl({1056'b0,32'h00051234,completion_header(cfg_header,16'h0200,RETRY ? CRS : SC,!RETRY,4,0)}),
        .rx_cpl_level(7'd0),.rx_cpl_prior(4'd0),.rx_post_pop(1'b0),.transactions_pending,
        .cpl_timeout,.rsp_valid,.rsp_ready(1'b1),.rsp_status,.rsp_cookie);

    task automatic change(input bit up);
        target_gen=up ? G : 1;
        @(negedge clk); pclk_change_ok=1;
        @(posedge clk);
        if (!clock_request) $fatal(1,"missing clock request");
        if (!LATE) half_ps=8000>>pclk_rate;
        // At 62.5 MHz 48,000 periods use 768 us, inside Recovery.Speed.
        repeat (up ? 250 : 48000) @(negedge clk);
        clock_switched=1;
        @(posedge clk);
        if (LATE) half_ps=8000>>pclk_rate;
        @(negedge clk); clock_switched=0;
        if (!pclk_change_ack || clock_request) $fatal(1,"bad clock ack");
        phy_status=1;
        @(negedge clk); phy_status=0; pclk_change_ok=0;
        @(negedge clk);
        if (!ready || pclk_change_ack) $fatal(1,"handover not complete");
        repeat (4000) @(negedge clk);
    endtask

    always @(posedge clk) if (rst_n) begin
        if (req_valid && req_ready && req_op==CFG_RD) begin
            cfg_started=$time;
            cfg_ticks=0;
        end else if (tick_us && cfg_started!=0) begin
            cfg_ticks++;
            if (cfg_ticks*64'd1000000>$time-cfg_started+64'd1000000)
                $fatal(1,"configuration clock ran ahead of elapsed time");
        end
        if (started && !timed_out && $time-started>50ms) $fatal(1,"Memory Read missed 50 ms");
        if (cpl_timeout && !retired) begin
            if (timed_out || $time-started<50us) $fatal(1,"early/repeated timeout");
            timed_out=1;
            $display("Gen%0d late=%b Memory Read timeout after %0d ps",G,LATE,$time-started);
        end
        if (retired && cpl_timeout && (!retry_started || cfg_ticks!=1000000+sent_at))
            $fatal(1,"unexpected timeout at %0d ticks",cfg_ticks);
        if (rsp_valid && rsp_cookie==MRD) begin
            if (!timed_out || retired || rsp_status!==TIMEOUT || !transactions_pending)
                $fatal(1,"Memory Read retirement");
            retired=1;
        end
    end
    initial begin
        repeat(2) @(negedge clk); rst_n=1;
        repeat(2) @(negedge clk); phy_status=1;
        @(negedge clk); phy_status=0; req_valid=1; req_op=CFG_RD;
        @(posedge clk);
        if (!ready || !req_ready || req_error) $fatal(1,"Configuration Read");
        cfg_header=tx_tlp[1184+:64];
        @(negedge clk); req_op=MRD;
        @(posedge clk); started=$time;
        if (!req_ready || req_error) $fatal(1,"Memory Read");
        @(negedge clk); req_valid=0;
        for (int i=0;i<60 && !retired;i++) begin change(1); change(0); end
        if (!retired || requester.age[0]!==cfg_ticks || cfg_ticks>=20000)
            $fatal(1,"configuration accounting, ticks=%0d age=%0d",cfg_ticks,requester.age[0]);
        if (RETRY) tx_ready=0;
        cpl_valid=1; @(posedge clk);
        if (!cpl_ready) $fatal(1,"configuration completion stalled");
        @(negedge clk); cpl_valid=0;
        if (RETRY) begin
            // Stall for more than two us, then grant on the us tick.
            repeat(150) begin
                if (!tx_valid[1] || tx_tlp[1184+:64]!==cfg_header || rsp_valid) $fatal(1,"lost retry");
                @(negedge clk);
            end
            while (!tick_us) @(negedge clk);
            tx_ready=2;
            @(posedge clk);
            if (!tx_valid[1] || !tick_us || tx_tlp[1184+:64]!==cfg_header)
                $fatal(1,"no retry on tick");
            retry_started=$time;
            @(negedge clk); sent_at=cfg_ticks;
            do @(negedge clk); while (!rsp_valid && cfg_ticks<=1000000);
            if (!rsp_valid || rsp_cookie!==CFG_RD || rsp_status!==TIMEOUT ||
                cfg_ticks!=1000000 || !transactions_pending || cpl_timeout)
                $fatal(1,"application timeout at %0d",cfg_ticks);
            do begin
                @(negedge clk);
                if (rsp_valid) $fatal(1,"duplicate response");
            end while (!cpl_timeout && cfg_ticks<=1000000+sent_at);
            if (!cpl_timeout || cfg_ticks!=1000000+sent_at ||
                $time-retry_started<1s || $time-retry_started>1s+16ns)
                $fatal(1,"retry wire deadline after %0d ps",$time-retry_started);
            @(negedge clk);
            if (transactions_pending || cpl_timeout || rsp_valid) $fatal(1,"retry not retired");
            $display("PASS CRS retry at %0d us, application at 1000000, wire at %0d us, %0d ps elapsed",
                     sent_at,cfg_ticks,$time-cfg_started);
        end else if (!rsp_valid || rsp_cookie!==CFG_RD || rsp_status!==SC || transactions_pending)
            $fatal(1,"Configuration Read retirement");
        if (!RETRY) $display("PASS separate deadlines: configuration completed after %0d ticks",cfg_ticks);
        $finish;
    end
    initial #1200ms $fatal(1,"deadline stalled");
endmodule
