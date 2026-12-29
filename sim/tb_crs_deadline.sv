// ENDING selects A's last attempt: 0 success, 1 CRS, 2 no reply, 3 DL_Down,
// 4 retry on the last host tick, 5/6 queued reply on/after the wire deadline.
module tb_crs_deadline #(parameter int ENDING=0);
    import pcie_tlp_pkg::*;
    bit clk, rst_n, dl_up, tick_us, req_valid, cpl_valid, rsp_ready;
    int elapsed_us=0, expect_cto=0;
    bit [1:0] tx_ready;
    bit [2:0] req_op;
    bit [15:0] req_cookie;
    bit [1183:0] cpl;
    wire req_ready, req_error, rsp_valid, rsp_last, cpl_timeout, transactions_pending;
    wire cpl_ready, unexpected_cpl, malformed_cpl;
    wire [1:0] tx_valid;
    wire [2367:0] tx_tlp;
    wire [7:0] tx_tag=tx_tlp[1184+48+:8];
    wire [15:0] rsp_cookie;
    wire [2:0] rsp_status;
    // Three unrelated packets arrive together. The head is driven below.
    bit [6:0] queued;
    bit [1:0] arrivals;
    wire [6:0] rx_cpl_level=queued+arrivals-(queued!=0 && cpl_valid && cpl_ready);
    always @(posedge clk) queued<=rx_cpl_level;
    always #5 clk=!clk;
    pcie_requester #(.ROOT_PORT(1),.TAGS(4)) dut (
        .clk,.rst_n,.tick_us,.cpl_tick_us(tick_us),.dl_active(dl_up),.dl_up,.bdf(16'd0),
        .bus_master(1'b1),.memory_enable(1'b1),.io_enable(1'b1),.isa_enable(1'b0),
        .d3hot(1'b0),.timeout_disable(1'b0),.rcb_128(1'b1),.mps(3'd0),.mrrs(3'd0),
        .secondary_bus(8'd2),.subordinate_bus(8'd2),.io_base(0),.io_limit(0),
        .mem_window(0),.pref_window(0),.pref_upper_base(0),.pref_upper_limit(0),
        .req_valid,.req_op,.req_addr(64'd0),.req_target(16'h0200),.req_cookie,
        .req_len(11'd1),.req_first_be(4'hf),.req_last_be(4'h0),.req_data(1024'd0),
        .req_ready,.req_error,.rsp_valid,.rsp_ready,.rsp_cookie,.rsp_status,.rsp_last,
        .tx_valid,.tx_ready,.tx_tlp,.cpl_valid,.rx_cpl_level,.rx_cpl_prior(4'd0),.rx_post_pop(1'b0),.cpl_ready,.cpl,
        .cpl_len(cpl[6] ? 11'd4 : 11'd3),.transactions_pending,.unexpected_cpl,.malformed_cpl,.cpl_timeout);

    always @(posedge clk) begin
        if (rst_n && (cpl_timeout!==(expect_cto!=0) || (cpl_timeout && elapsed_us!=expect_cto)))
            $fatal(1,"wire timeout=%b at %0d us, expected deadline %0d",cpl_timeout,elapsed_us,expect_cto);
        if (cpl_timeout) $display("wire timeout at %0d us",elapsed_us);
        if (tick_us) elapsed_us++;
    end

    task automatic issue(input int tag, key, input bit write=0);
        req_valid=1; req_op=write ? CFG_WR : CFG_RD; req_cookie=key;
        #1;
        if (!req_ready || req_error || !tx_valid[1] || tx_tag!==tag[7:0])
            $fatal(1,"cookie %0d expected Tag %0d, got %0d",key,tag,tx_tag);
        @(negedge clk);
        req_valid=0;
    endtask
    task automatic present(input int tag, input logic [2:0] status);
        cpl=0; cpl[7:0]=status==SC ? CPLD : CPL; cpl[31:24]=status==SC;
        cpl[47:32]=16'h0002; cpl[55:53]=status; cpl[63:56]=4; cpl[87:80]=tag;
        cpl_valid=1; #1;
    endtask
    task automatic complete(input int tag, input logic [2:0] status, input bit stale=0);
        present(tag,status);
        if (!cpl_ready || unexpected_cpl!==stale || malformed_cpl) $fatal(1,"completion Tag %0d",tag);
        @(negedge clk);
        cpl_valid=0;
    endtask
    task automatic check_result(input int key, input logic [2:0] status);
        if (!rsp_valid || !rsp_last || rsp_cookie!==key[15:0] || rsp_status!==status)
            $fatal(1,"expected cookie %0d status %0d, got %0d/%0d",key,status,rsp_cookie,rsp_status);
    endtask

    initial if (ENDING==5 || ENDING==6) begin
        @(negedge clk);
        rst_n=1; dl_up=1; tx_ready=2;
        issue(0,10);
        tx_ready=0; tick_us=1; complete(0,CRS);
        tx_ready=2; tick_us=0;
        if (elapsed_us!=1 || !tx_valid[1] || tx_tag!==0) $fatal(1,"retry at 1 us");
        @(negedge clk);
        tick_us=1; repeat (999998) @(negedge clk);
        arrivals=3; @(negedge clk); // Host deadline, three unrelated replies queued.
        if (elapsed_us!=1000000 || queued!=3 || rsp_valid) $fatal(1,"host cutoff");
        arrivals=ENDING==5; complete(1,SC,1); // Wire deadline, two older replies remain.
        tick_us=0; arrivals=ENDING==6; complete(2,SC,1);
        arrivals=0; complete(3,SC,1);
        present(0,SC);
        if (queued!=1 || cpl_ready || rsp_valid) $fatal(1,"host timeout arbitration");
        expect_cto=ENDING==6 ? 1000001 : 0;
        @(negedge clk);
        expect_cto=0; rsp_ready=1;
        check_result(10,TIMEOUT);
        if (!cpl_ready || malformed_cpl || unexpected_cpl!==(ENDING==6))
            $fatal(1,"wire cutoff, unexpected=%b",unexpected_cpl);
        @(negedge clk); cpl_valid=0;
        if (queued || rsp_valid || transactions_pending || tx_valid[1]) $fatal(1,"duplicate or leaked A");
        $display("PASS ENDING=%0d: one host timeout, wire timeout and late reply=%b",ENDING,ENDING==6);
        $finish;
    end else begin
        @(negedge clk);
        rst_n=1; dl_up=1; tx_ready=2;
        issue(0,10); issue(1,11,1); issue(2,12);
        tick_us=1; repeat (100) @(negedge clk); tick_us=0;
        tx_ready=0; complete(0,CRS);
        tick_us=1; repeat (100) @(negedge clk); tick_us=0;
        tx_ready=2;
        if (!tx_valid[1] || tx_tag!==0) $fatal(1,"A retry");
        @(negedge clk);
        tx_ready=0; complete(2,CRS);
        if (!tx_valid[1] || tx_tag!==2) $fatal(1,"C retry not queued");
        tick_us=1; repeat (1000000-200-1) @(negedge clk);
        if (!tx_valid[1] || tx_tag!==2) $fatal(1,"C dropped before deadline");
        if (ENDING==4) begin
            tick_us=0; complete(0,CRS);
            tx_ready=2; tick_us=1;
            if (!tx_valid[1] || tx_tag!==0) $fatal(1,"final retry handshake");
        end
        @(negedge clk); tick_us=0; tx_ready=2; #1;
        if (rsp_valid) $fatal(1,"early host result");

        // The queue takes one expired Tag per cycle, lowest first.
        rsp_ready=1;
        for (int i=0;i<3;i++) begin
            if (tx_valid[1]) $fatal(1,"retry at host deadline");
            expect_cto=i==1 ? 1000000 : 0;
            @(negedge clk);
            check_result(10+i,TIMEOUT);
        end
        expect_cto=0;
        @(negedge clk);
        if (rsp_valid || tx_valid[1] || !transactions_pending) $fatal(1,"expected only A in flight");

        // B and C can be reused. A must stay reserved until its retry ends.
        issue(1,21); issue(2,22);
        complete(1,SC); check_result(21,SC);
        complete(2,SC); check_result(22,SC);
        @(negedge clk);
        rsp_ready=0; tick_us=1;
        repeat (199) @(negedge clk);
        tick_us=0;
        if (rsp_valid || !transactions_pending) $fatal(1,"A retired early");
        case (ENDING)
            0: complete(0,SC);
            1: complete(0,CRS);
            2: begin
                tick_us=1; @(negedge clk); tick_us=0;
                expect_cto=1000200; @(negedge clk); expect_cto=0;
            end
            3: begin
                dl_up=0; @(negedge clk); dl_up=1;
                @(negedge clk);
            end
            4: begin
                // One second after the latest retry, not its predecessor.
                tick_us=1; repeat (1000000-199) @(negedge clk); tick_us=0;
                expect_cto=2000000; @(negedge clk); expect_cto=0;
            end
        endcase
        if (rsp_valid || tx_valid[1] || transactions_pending) $fatal(1,"duplicate or leaked A");
        issue(0,30);
        complete(0,SC); check_result(30,SC);
        rsp_ready=1; @(negedge clk);
        if (rsp_valid || tx_valid[1] || transactions_pending) $fatal(1,"duplicate after reuse");
        $display("PASS ENDING=%0d: three host deadlines, B wire timeout, A released once",ENDING);
        $finish;
    end
endmodule
