// Keep two late replies behind a Posted write. Only timed-out Tags
// must wait. A different Tag can be issued and completed in parallel.
module tb_cpl_retire #(parameter bit ROOT=0, PREISSUE=0);
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit clk, rst_n, up, tick_us, req_valid, rsp_ready, release_post;
    bit [1:0] accept;
    bit [2*T-1:0] packets;
    bit [21:0] sizes;
    bit [15:0] req_cookie;
    bit [2:0] req_op;
    wire [2:0] valid;
    wire [3*T-1:0] data;
    wire [32:0] dwords;
    wire [6:0] rx_cpl_level;
    wire [2*T-1:0] tx_tlp;
    wire [1:0] tx_valid;
    wire req_ready, req_error, rsp_valid, rsp_last, cpl_ready, transactions_pending;
    wire unexpected_cpl, malformed_cpl, cpl_timeout, overflow;
    wire [15:0] rsp_cookie;
    wire [2:0] rsp_status;
    wire [1023:0] rsp_data;
    always #5 clk=!clk;
    pcie_rx_queues #(.ROOT_PORT(ROOT),.NT(2),.DEPTH(2),.CPL_DEPTH(64)) fifo(
        .clk,.rst_n,.link_up(up),.posted_cfg(1'b1),.accept,.packets,.sizes,
        .valid,.ready({cpl_ready,1'b1,release_post}),.data,.dwords,.rx_cpl_level,.overflow);
    pcie_requester #(.ROOT_PORT(ROOT),.TAGS(4)) dut(
        .clk,.rst_n,.tick_us,.dl_active(up),.dl_up(up),.bdf(16'h0010),
        .bus_master(1'b1),.memory_enable(1'b1),.d3hot(1'b0),.timeout_disable(1'b0),
        .rcb_128(1'b0),.mps(3'd0),.mrrs(3'd0),.mem_window(32'h8ff08000),
        .secondary_bus(8'd2),.subordinate_bus(8'd2),.req_target(16'h0200),
        .req_valid,.req_ready,.req_error,.req_cookie,.req_op,
        .req_addr(req_op==CFG_RD ? 64'd0 : 64'h80000000+128*req_cookie),
        .req_len(11'd1),.req_first_be(4'hf),.req_last_be(4'h0),.tx_ready(2'b11),.tx_valid,.tx_tlp,
        .cpl_valid(valid[2]),.cpl_ready,.cpl(data[2*T+:T]),.cpl_len(dwords[32:22]),.rx_cpl_level,
        .transactions_pending,.unexpected_cpl,.malformed_cpl,.cpl_timeout,
        .rsp_valid,.rsp_ready,.rsp_cookie,.rsp_status,.rsp_last,.rsp_data);
    int late, expired, malformed;
    bit expect_retry;
    always @(posedge clk) if (!rst_n) begin
        late=0; expired=0; malformed=0;
    end else begin
        if (overflow || req_error || tx_valid[1]!=(req_valid || expect_retry)) $fatal(1,"request or retry");
        if (cpl_timeout) expired++;
        if (unexpected_cpl) late++;
        if (malformed_cpl) malformed++;
    end
    task automatic step;
        @(negedge clk); accept=0; req_valid=0; rsp_ready=0;
    endtask
    task automatic issue(input int key, tag, input logic [2:0] op=MRD);
        req_valid=1; req_cookie=key; req_op=op; #1;
        if (!req_ready || tx_valid!==2 || tx_tlp[T+48+:8]!==8'(tag))
            $fatal(1,"request %0d Tag %0d expected %0d",key,tx_tlp[T+48+:8],tag);
        step();
    endtask
    task automatic offer(input int tag, value, input bit post=0, crs=0, broken=0);
        packets=96'h00100000_0f000002_01000040; // One DW MWr to 1000h
        packets[T+:32]=crs ? 32'h0000000a : 32'h0100004a;
        packets[T+32+:32]=crs ? 32'h04400002 : 32'h04000002;
        packets[T+64+:16]=16'h1000;
        packets[T+80+:8]=8'(tag);
        packets[T+96+:32]=value;
        sizes={crs || broken ? 11'd3 : 11'd4,11'd4};
        accept={1'b1,post};
    endtask
    task automatic pop(input int key, input logic [2:0] status);
        if (!rsp_valid || !rsp_last || rsp_cookie!==key[15:0] || rsp_status!==status ||
            (status==SC && rsp_data[31:0]!==32'h12000000+key))
            $fatal(1,"cookie=%h status=%h data=%h",rsp_cookie,rsp_status,rsp_data[31:0]);
        rsp_ready=1; step();
    endtask
    task automatic run(input int depth, input bit blocked, crs, disconnect);
        rst_n=0; up=0; release_post=0; step(); rst_n=1; up=1;
        issue(1,0,crs ? CFG_RD : MRD); issue(2,1,crs ? CFG_RD : MRD);
        // The timer runs alone until the edge before expiry. No further
        // microsecond tick occurs during the two timeout grants.
        tick_us=1; repeat((crs ? 1000000 : 20000)-1) step(); tick_us=0;
        if (depth==64) begin
            offer(0,0,1); step();
            repeat(62) begin offer(0,0); step(); end
        end
        if (depth!=64) offer(0,32'hdeadbeef,blocked,crs);
        tick_us=1; step(); tick_us=0;
        if (!cpl_timeout || valid[2]===blocked) $fatal(1,"first timeout or ordering");
        step();
        // The second timeout snapshots the new tail, including a malformed
        // Completion. A spare Tag remains available during arbitration.
        if (depth>1) offer(1,0,0,crs,!crs);
        if (disconnect) step(); else issue(3,2);
        if (expired!=2) $fatal(1,"missing timeouts");
        if (disconnect) begin
            pop(1,TIMEOUT); pop(2,TIMEOUT);
            // The RP retains its older Posted write through DL_Down.
            up=0; release_post=1; step(); up=1;
        end else begin
            if (blocked) begin
                if (valid[2] || !valid[0]) $fatal(1,"passed Posted write");
                release_post=1; step();
            end
            // Replace the first old entry on its own dequeue edge, even
            // when full. This newer reply must not delay Tag reuse.
            offer(2,32'h12000003);
            repeat(depth-1) step();
            issue(5,3);
            if (late+malformed!=depth || malformed!=(depth>1 && !crs))
                $fatal(1,"old replies consumed=%0d malformed=%0d",late,malformed);
        end
        issue(4,0);
        offer(0,32'h12000004); step();
        // The new Tag 0 returns before the older, unrelated Tag 3.
        if (!disconnect) begin offer(3,32'h12000005); step(); end
        step();
        if (!disconnect) begin pop(1,TIMEOUT); pop(2,TIMEOUT); pop(3,SC); end
        pop(4,SC);
        if (!disconnect) pop(5,SC);
        if (transactions_pending || rsp_valid || dut.reserved || dut.queued || dut.held)
            $fatal(1,"Tag or response leak");
        $display("PASS ROOT=%b prefix=%0d blocked=%b CRS=%b disconnect=%b",ROOT,depth,blocked,crs,disconnect);
    endtask
    // A stale success arrives behind a Posted write before the new
    // request can possibly have reached the Completer.
    task automatic preissue(input bit crs);
        rst_n=0; up=0; release_post=0; step(); rst_n=1; up=1;
        issue(1,0,crs ? CFG_RD : MRD);
        if (crs) begin
            offer(0,0,0,1); step();
            offer(0,32'hdeadbeef,1); step();
            expect_retry=1; #1;
            if (tx_tlp[T+:8]!==4 || tx_tlp[T+48+:8]!==0) $fatal(1,"wrong retry");
            step(); expect_retry=0;
        end else begin
            tick_us=1; repeat(20000) step(); tick_us=0;
            step(); pop(1,TIMEOUT);
            offer(0,32'hdeadbeef,1); issue(2,0);
        end
        issue(3,1);
        if (valid[2] || !valid[0]) $fatal(1,"ordering");
        release_post=1; offer(1,32'h12000003); step();
        offer(0,32'h12000000+(crs ? 1 : 2)); step();
        if (late!=1 || rsp_valid)
            $fatal(1,"CRS=%b unexpected=%0d stale cookie=%0d data=%h",crs,late,rsp_cookie,rsp_data[31:0]);
        step(); pop(3,SC); pop(crs ? 1 : 2,SC);
        if (expired!=!crs || malformed || transactions_pending || rsp_valid || dut.reserved)
            $fatal(1,"incorrect retirement");
        $display("PASS ROOT=%b CRS=%b discarded old reply and returned both new results",ROOT,crs);
    endtask
    // Tag 0 starts behind a full queue. Tag 1 starts at the first
    // dequeue and must also ignore the replacement on that edge.
    task automatic full_prefix;
        rst_n=0; up=0; release_post=0; step(); rst_n=1; up=1;
        offer(0,32'hdeadbeef,1); step();
        repeat(63) begin offer(0,32'hdeadbeef); step(); end
        issue(1,0);
        release_post=1; step();
        offer(1,32'hdeadcafe); issue(2,1);
        offer(0,32'h12000001); step();
        offer(1,32'h12000002); repeat(63) step();
        if (late!=65 || malformed || rsp_valid) $fatal(1,"prefix mismatch %0d",late);
        step(); pop(1,SC); pop(2,SC);
        if (transactions_pending || rsp_valid || dut.reserved) $fatal(1,"full prefix retirement");
        $display("PASS ROOT=%b full prefix and replacement on issue",ROOT);
    endtask
    initial if (PREISSUE) begin
        if (ROOT) preissue(1);
        preissue(0);
        full_prefix();
        $finish;
    end else begin
        run(1,0,0,0);
        run(2,1,0,0);
        run(64,1,0,0);
        run(2,1,0,1);
        if (ROOT) run(2,1,1,0);
        $finish;
    end
endmodule
