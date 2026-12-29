// One page fills the response queue. A Posted write holds delivery for 4 us.
module tb_cpl_deadline #(parameter bit ROOT=0, LATE=0, NEWER=0);
    import pcie_tlp_pkg::*;
    localparam int T=1184, BYTES=ROOT ? 128 : 64, N=4096/BYTES;
    bit clk, rst_n, warm, accept, release_post, req_valid, rsp_ready;
    bit [T-1:0] packets;
    bit [10:0] sizes;
    bit [15:0] req_cookie;
    wire [2:0] valid;
    wire [3*T-1:0] data;
    wire [32:0] dwords;
    wire [$clog2(N):0] rx_cpl_level;
    wire [1:0] rx_cpl_prior;
    wire rx_post_pop=valid[0] && release_post;
    wire [2*T-1:0] tx_tlp;
    wire [1:0] tx_valid;
    wire req_ready, req_error, rsp_valid, rsp_last, cpl_ready, transactions_pending;
    wire unexpected_cpl, malformed_cpl, cpl_timeout, overflow;
    wire [15:0] rsp_cookie;
    wire [2:0] rsp_status;
    wire [1023:0] rsp_data;
    wire [12:0] rsp_byte_count;
    wire [10:0] rsp_len;
    wire [6:0] rsp_lower;
    wire rsp_poisoned;
    wire [1075:0] response={rsp_cookie,rsp_status,rsp_len,rsp_byte_count,rsp_lower,rsp_last,rsp_poisoned,rsp_data};
    int cycles=0, expired=0, stale=0, timely=0;
    always #1 clk=!clk;
    // Accelerate only the idle wait. Use 500 clocks/us from the first write.
    wire tick_us=warm || cycles%500==499;
    wire page_read=req_cookie==1;
    pcie_rx_queues #(.ROOT_PORT(ROOT),.DEPTH(2),.CPL_DEPTH(N)) fifo(
        .clk,.rst_n,.link_up(rst_n),.posted_cfg(1'b1),.accept,.packets,.sizes,
        .valid,.ready({cpl_ready,1'b1,release_post}),.data,.dwords,.rx_cpl_level,.rx_cpl_prior,.overflow);
    pcie_requester #(.ROOT_PORT(ROOT),.TAGS(2),.CPL_DEPTH(N),.RX_DEPTH(2)) dut(
        .clk,.rst_n,.tick_us,.cpl_tick_us(tick_us),.dl_active(rst_n),.dl_up(rst_n),.bdf(16'h0010),
        .bus_master(1'b1),.memory_enable(1'b1),.d3hot(1'b0),.timeout_disable(1'b0),
        .rcb_128(1'b0),.mps(3'd0),.mrrs(3'd5),.mem_window(32'h8ff08000),
        .req_valid,.req_ready,.req_error,.req_cookie,.req_op(MRD),.req_addr(64'h80000000),
        .req_len(page_read ? 11'd1024 : 11'd1),.req_first_be(4'hf),.req_last_be(page_read ? 4'hf : 4'h0),
        .tx_ready(2'b11),.tx_valid,.tx_tlp,.cpl_valid(valid[2]),.cpl_ready,.cpl(data[2*T+:T]),
        .cpl_len(dwords[32:22]),.rx_cpl_level,.rx_cpl_prior,.rx_post_pop,
        .transactions_pending,.unexpected_cpl,.malformed_cpl,
        .cpl_timeout,.rsp_valid,.rsp_ready,.rsp_cookie,.rsp_status,.rsp_last,.rsp_data,.rsp_len,.rsp_byte_count,
        .rsp_lower,.rsp_poisoned);

    always @(posedge clk) if (rst_n) begin
        if (warm) cycles<=0; else cycles<=cycles+1;
        if (overflow) $fatal(1,"new Completion lost: full RX queue, timeouts=%0d, cycle=%0d",expired,cycles);
        if (req_error || malformed_cpl) $fatal(1,"bad request or completion");
        if (cycles<2000 && rsp_valid) $fatal(1,"response passed older write");
        if (valid[2] && cpl_ready && cycles<1000) begin
            if (rx_cpl_prior!==1) $fatal(1,"wrong earlier write count");
            timely++;
        end
        if (cpl_timeout) expired++;
        if (unexpected_cpl) stale++;
    end
    task automatic step;
        @(negedge clk); accept=0;
    endtask
    task automatic post(input int value);
        packets={value,96'h00100000_0f000002_01000040};
        sizes=4; accept=1; step();
    endtask
    task automatic reply(input int tag, bytes, remaining, value);
        packets=0; packets[7:0]=CPLD; packets[31:24]=bytes/4;
        packets[47:32]=16'h0002; {packets[51:48],packets[63:56]}=remaining;
        packets[79:64]=16'h1000; packets[87:80]=tag; packets[94:88]=bytes==4 ? 0 : -remaining;
        packets[127:96]=value; sizes=3+bytes/4; accept=1; step();
    endtask
    initial begin
        int tag, second_tag;
        logic [1075:0] frozen;
        step(); rst_n=1; req_cookie=1; req_valid=1;
        @(posedge clk);
        if (!req_ready || tx_valid!==2 || tx_tlp[T+48+:8]!==0) $fatal(1,"page read");
        step(); req_valid=0; warm=1; repeat (19998) step(); warm=0;
        post(1);
        for (int i=0;i<N-LATE;i++) begin
            repeat (7) step();
            reply(0,BYTES,4096-i*BYTES,100+i);
        end
        if (NEWER) post(2);
        while (cycles<1003) step();
        if (!valid[0] || data[127:96]!==1 || rx_cpl_level!==0 || timely!=N-LATE || expired!=LATE || stale)
            $fatal(1,"timely=%0d timeouts=%0d unexpected=%0d",timely,expired,stale);
        if (LATE) reply(0,BYTES,BYTES,100+N-1);
        req_cookie=2; req_valid=1;
        while (cycles<2000) begin
            @(posedge clk);
            if (tx_valid[1] || req_ready) $fatal(1,"early reuse of full response space");
            step();
        end
        release_post=1; step(); release_post=0;
        rsp_ready=1;
        for (int i=0;i<N;i++) begin
            @(posedge clk);
            if (!rsp_valid || valid[0]!==NEWER || (NEWER && data[127:96]!==2))
                $fatal(1,"old page blocked or newer write lost at fragment %0d",i);
            if (rsp_cookie!==1 || rsp_last!==(i==N-1) || rsp_byte_count!==4096-i*BYTES)
                $fatal(1,"page fragment %0d",i);
            if (LATE && i==N-1) begin
                if (rsp_status!==TIMEOUT || rsp_len!==0) $fatal(1,"missing real timeout");
            end else if (rsp_status!==SC || rsp_len!==BYTES/4 || rsp_data[31:0]!==100+i)
                $fatal(1,"wrong fragment %0d",i);
            if (req_valid) begin
                if (!req_ready || !tx_valid[1]) $fatal(1,"no grant on response pop %0d",i);
                if (i==0) tag=tx_tlp[T+48+:8];
                else second_tag=tx_tlp[T+48+:8];
            end
            step(); req_valid=NEWER && i==0; req_cookie=3;
        end
        rsp_ready=0;
        reply(tag,4,4,999);
        if (NEWER) begin
            repeat (2) step();
            if (!valid[0] || rsp_valid) $fatal(1,"new response passed newer write");
            reply(second_tag,4,4,888);
            release_post=1; @(posedge clk);
            if (!rx_post_pop || !valid[2] || !cpl_ready || rx_cpl_prior!==1)
                $fatal(1,"missing simultaneous Posted and Completion handshakes");
            step(); release_post=0;
        end
        while (!rsp_valid) step();
        if (!rsp_last || rsp_status!==SC || rsp_cookie!==2 || rsp_data[31:0]!==999)
            $fatal(1,"new Tag %0d",tag);
        frozen=response;
        repeat (3) begin
            step();
            if (!rsp_valid || response!==frozen) $fatal(1,"stalled response changed");
        end
        rsp_ready=1; step();
        if (NEWER) begin
            if (!rsp_valid || !rsp_last || rsp_status!==SC || rsp_cookie!==3 || rsp_data[31:0]!==888)
                $fatal(1,"new Tag %0d still blocked",second_tag);
            step();
        end
        if (expired!=LATE || stale!=LATE || rsp_valid || transactions_pending || rx_cpl_level!=0 || valid[0])
            $fatal(1,"timeouts=%0d unexpected=%0d",expired,stale);
        $display("PASS ROOT=%b LATE=%b NEWER=%b: %0d timely, %0d timeout, 4 us Posted hold, new Tag %0d",
                 ROOT,LATE,NEWER,timely,expired,tag);
        $finish;
    end
    initial #50000 $fatal(1,"deadline scenario stalled");
endmodule
