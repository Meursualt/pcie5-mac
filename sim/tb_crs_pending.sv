// Base 5.0 Table 7-21. Check Device Status separately from PM drain.
module tb_crs_pending #(parameter int SWITCH=0);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit clk, rst_n, dl_up, manual_tick, csr_write, req_valid, turn_off, split;
    bit [11:0] csr_addr;
    bit [31:0] csr_wdata=32'h00020200;
    bit [15:0] req_cookie, req_target=16'h0200;
    bit [2:0] tx_ready, rx_tlp_valid;
    bit [3*T-1:0] rx_tlp;
    bit [32:0] rx_dwords;
    bit [5:0] state=pcie_pkg::L0;
    bit [2:0] gen=SWITCH!=0 ? 1 : 5;
    wire tick_us, cpl_tick_us;
    wire [31:0] csr_rdata;
    wire [3*T-1:0] tx_tlp;
    wire [2:0] tx_valid, rx_ready, rsp_status;
    wire [15:0] rsp_cookie;
    wire [10:0] rsp_len;
    wire [12:0] rsp_byte_count;
    wire [6:0] rsp_lower;
    wire [1023:0] rsp_data;
    wire [3:0] errors;
    wire transactions_pending, req_ready, req_error, rsp_valid, rsp_last;
    int half_ns=SWITCH!=0 ? 8 : 5;
    always #(half_ns) clk=!clk;
    pcie_tl #(.ROOT_PORT(1),.LANES(1),.TAGS(2)) rp(
        .clk,.rst_n,.tick_us,.cpl_tick_us,.dl_up,.dl_active(dl_up),.link_up(dl_up),.outstanding(1'b0),
        .state,.gen,.transactions_pending,.errors,
        .csr_addr,.csr_be(4'hf),.csr_wdata,.csr_write,.csr_rdata,
        .req_valid,.req_ready,.req_error,.req_addr(split ? 64'h8000107c : 64'd0),
        .req_op(split ? MRD : CFG_RD),.req_target,.req_cookie,.req_len(split ? 11'd2 : 11'd1),
        .req_data(1024'd0),.req_first_be(split ? 4'hc : 4'hf),.req_last_be(split ? 4'h3 : 4'h0),
        .rsp_valid,.rsp_ready(1'b1),.rsp_cookie,.rsp_status,.rsp_len,.rsp_byte_count,.rsp_lower,.rsp_last,.rsp_data,
        .tx_valid,.tx_tlp,.tx_ready,.rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,
        .rx_cpl_level(7'd0),.rx_cpl_prior(4'd0),.turn_off,.aspm_reject(1'b0),.irq_valid(1'b0),
        .correctable(2'd0),.rejected_poison(2'b0),.fatal_error(2'd0),.old_post(1'b0));

    task automatic pending(input bit issued, busy);
        #100ps;
        if ({csr_rdata[21],transactions_pending}!=={issued,busy})
            $fatal(1,"TP/PM=%b%b expected %b%b",csr_rdata[21],transactions_pending,issued,busy);
    endtask
    logic [95:0] header;
    task automatic issue(input int key, tag);
        req_cookie=key; req_valid=1; #100ps;
        header=tx_tlp[T+:96];
        if (!req_ready || req_error || !tx_valid[1] || header[55:48]!==tag[7:0])
            $fatal(1,"issue cookie %0d",key);
        @(negedge clk); req_valid=0;
        pending(1,1);
    endtask
    task automatic complete(input int tag, input logic [2:0] status,
                            input logic [12:0] bytes=4, input logic [6:0] lower=0,
                            input logic [31:0] data=0);
        rx_tlp[2*T+:128]={data,completion_header(64'(tag)<<48,SWITCH!=0 && tag==1 ? 16'h0201 : 16'h0200,
                                                  status,status==SC,bytes,lower)};
        rx_dwords[32:22]=status==SC ? 4 : 3;
        rx_tlp_valid=4; #100ps;
        if (!rx_ready[2]) $fatal(1,"completion blocked");
        @(negedge clk); rx_tlp_valid=0;
    endtask
    task automatic result(input int key, input logic [2:0] status);
        if ({rsp_valid,rsp_cookie,rsp_status}!=={1'b1,key[15:0],status})
            $fatal(1,"missing response cookie %0d",key);
    endtask
    always @(posedge clk)
        if (turn_off && transactions_pending && tx_valid[0]) $fatal(1,"premature PME_Turn_Off");

    if (SWITCH!=0) begin : recovery
        bit phy_status, pclk_change_ok, clock_switched, timeout_rsp;
        wire clock_request, pclk_change_ack, ready;
        wire [4:0] timer_pclk, pclk_rate;
        int us=0, cfg_us=0, replies=0, edges=0;
        pcie_pipe #(.LANES(1),.PCLK_GEN2_KHZ(250000)) pipe_ctl(
            .clk,.rst_n,.target_gen(gen),.target_power(4'd0),.detect(1'b0),.tx_enable(1'b0),
            .rx_status(3'd0),.phy_status,.pclk_change_ok,.clock_switched,.clock_request,
            .pclk_change_ack,.timer_pclk,.pclk_rate,.ready);
        pcie_tick timer(.*);

        // After pulse 19,990 one old edge contributes 16 ns. A further
        // 1,248 handover edges at 8 ns reach 20,000 us. The FIFO is empty.
        wire due=clock_request && edges==1248;
        always @(posedge clk) if (rst_n) begin
            if (clock_request) begin
                if (edges==1247 && (us!=19999 || !cpl_tick_us)) $fatal(1,"deadline edge");
                edges<=edges+1;
            end
            if (errors!==(due ? 4'h2 : 4'h0)) $fatal(1,"errors %h at %0d us",errors,us);
            if (due && !csr_rdata[21]) $fatal(1,"lost outstanding read");
            if (timeout_rsp) begin
                result(20,TIMEOUT);
                if ({rsp_last,rsp_len,rsp_byte_count,rsp_lower}!=={1'b1,11'd0,13'd2,7'd0} ||
                    !csr_rdata[17] || csr_rdata[21] || !transactions_pending)
                    $fatal(1,"split timeout or CRS pending");
            end
            if (rsp_valid) replies++;
            timeout_rsp<=due;
            if (cpl_tick_us) us<=us+1;
            if (tick_us) cfg_us<=cfg_us+1;
        end

        initial begin
            repeat (2) @(negedge clk); rst_n=1;
            repeat (2) @(negedge clk); phy_status=1;
            @(negedge clk); phy_status=0; dl_up=1; csr_addr=12'h018; csr_write=1;
            @(negedge clk); csr_addr=12'h020; csr_wdata=32'h80008000;
            @(negedge clk); csr_addr=12'h004; csr_wdata=6;
            @(negedge clk); csr_write=0; csr_addr=12'h068; tx_ready=7;
            // First NP is issued before the first pulse. Two bytes on each side of the RCB.
            split=1; issue(20,0);
            wait(us==19950); @(negedge clk);
            complete(0,SC,4,7'h7e,32'h12340000);
            result(20,SC);
            if ({rsp_last,rsp_len,rsp_byte_count,rsp_lower,rsp_data[31:0]}!==
                {1'b0,11'd1,13'd4,7'h7e,32'h12340000}) $fatal(1,"first fragment");
            // Function 1 is still initializing after its own reset (2.3.1).
            split=0; req_target=16'h0201; issue(21,1);
            tx_ready=0; complete(1,CRS); pending(1,1);
            state=pcie_pkg::RC_LOCK;
            wait(us==19990); @(negedge clk);
            state=pcie_pkg::RC_SPEED; gen=2;
            // Change the physical clock at the request or just before its acknowledgement.
            @(posedge clk); #1;
            if (SWITCH==1) half_ns=2;
            @(negedge clk); pclk_change_ok=1; #1;
            if (!clock_request || pclk_rate!=2 || timer_pclk!=0) $fatal(1,"Gen2 clock request");
            repeat (1600) @(posedge clk);
            #1; half_ns=2;
            @(negedge clk);
            pending(0,1);
            if (us!=20002 || cfg_us!=19996 || replies!=2) $fatal(1,"handover %0d/%0d",us,cfg_us);
            clock_switched=1;
            @(negedge clk); clock_switched=0; phy_status=1;
            if (!pclk_change_ack || clock_request) $fatal(1,"clock ack");
            @(negedge clk); phy_status=0; pclk_change_ok=0;
            @(negedge clk);
            if (!ready || pclk_change_ack || !tx_valid[1] || tx_tlp[T+:96]!==header)
                $fatal(1,"lost CRS retry");
            state=pcie_pkg::L0; tx_ready=7; pending(0,1);
            @(negedge clk); pending(1,1);
            complete(0,SC,2,0,32'h5678); pending(1,1);
            complete(1,SC,4,0,32'h00051234); pending(0,0); result(21,SC);
            if (!rsp_last || rsp_len!=1 || rsp_data[31:0]!==32'h00051234) $fatal(1,"retry data");
            req_target=16'h0200; issue(22,0);
            complete(0,SC,4,0,32'h00061234); pending(0,0); result(22,SC);
            if (!rsp_last || rsp_len!=1 || rsp_data[31:0]!==32'h00061234) $fatal(1,"reused Tag data");
            @(negedge clk);
            if (replies!=4 || rsp_valid) $fatal(1,"duplicate response");
            $display("PASS Gen1 to Gen2: split timeout during PCLK handover, queued CRS, late tail, Tag reuse SWITCH=%0d",SWITCH);
            $finish;
        end
        initial #21ms $fatal(1,"clock stalled");
    end else begin : disconnect
        assign tick_us=manual_tick;
        assign cpl_tick_us=manual_tick;
        initial begin
            repeat (2) @(negedge clk);
            rst_n=1; dl_up=1; csr_addr=12'h018; csr_write=1;
            @(negedge clk); csr_write=0; csr_addr=12'h068;
            req_cookie=1; req_valid=1; pending(0,0);
            @(negedge clk); tx_ready=7;
            issue(1,0); issue(2,1);
            // Drop the link with one queued retry and one request on the wire.
            tx_ready=5; complete(0,CRS); pending(1,1);
            dl_up=0; pending(0,1); @(negedge clk);
            pending(0,1); result(1,UR);
            dl_up=1; pending(0,1); @(negedge clk);
            pending(0,0); result(2,UR);
            @(negedge clk);

            tx_ready=7; issue(10,0); issue(11,1);
            tx_ready=5; complete(0,CRS);
            pending(1,1); // Tag 1 is still outstanding.
            complete(1,SC); result(11,SC);
            turn_off=1; manual_tick=1;
            repeat (8) begin
                pending(0,1);
                if (!tx_valid[1]) $fatal(1,"missing queued retry");
                @(negedge clk);
            end
            manual_tick=0; tx_ready=7; pending(0,1);
            if (!tx_valid[1] || tx_tlp[T+48+:8]!==0) $fatal(1,"retry handshake");
            @(negedge clk); pending(1,1);
            manual_tick=1; repeat (1000000-8) @(negedge clk); manual_tick=0;
            @(negedge clk); result(10,TIMEOUT);
            pending(1,1); // The host has its result, but the retry is live.
            complete(0,SC); pending(0,0);
            if (rsp_valid || !tx_valid[0] || tx_tlp[63:56]!==8'h19) $fatal(1,"PM drain");
            $display("PASS Device Status 068h[21] and PM drain: DL_Down, CRS, concurrent Tag, live retry after host timeout");
            $finish;
        end
    end
endmodule
