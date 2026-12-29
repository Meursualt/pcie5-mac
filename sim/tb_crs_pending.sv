// Base 5.0 Table 7-21. Check Device Status separately from PM drain.
module tb_crs_pending;
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit clk, rst_n, dl_up, tick_us, csr_write, req_valid, turn_off;
    bit [11:0] csr_addr;
    bit [15:0] req_cookie;
    bit [2:0] tx_ready, rx_tlp_valid;
    bit [3*T-1:0] rx_tlp;
    bit [32:0] rx_dwords;
    wire [31:0] csr_rdata;
    wire [3*T-1:0] tx_tlp;
    wire [2:0] tx_valid, rx_ready, rsp_status;
    wire [15:0] rsp_cookie;
    wire transactions_pending, req_ready, req_error, rsp_valid;
    always #5 clk=!clk;
    pcie_tl #(.ROOT_PORT(1),.LANES(1),.TAGS(2)) rp(
        .clk,.rst_n,.tick_us,.cpl_tick_us(tick_us),.dl_up,.dl_active(dl_up),.link_up(dl_up),.outstanding(1'b0),
        .state(pcie_pkg::L0),.gen(3'd5),.transactions_pending,
        .csr_addr,.csr_be(4'h7),.csr_wdata(32'h00020200),.csr_write,.csr_rdata,
        .req_valid,.req_ready,.req_error,.req_addr(64'd0),.req_op(CFG_RD),.req_target(16'h0200),.req_cookie,
        .req_len(11'd1),.req_data(1024'd0),.req_first_be(4'hf),.req_last_be(4'b0),
        .rsp_valid,.rsp_ready(1'b1),.rsp_cookie,.rsp_status,
        .tx_valid,.tx_tlp,.tx_ready,.rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,
        .rx_cpl_level(7'd0),.rx_cpl_prior(4'd0),.turn_off,.aspm_reject(1'b0),.irq_valid(1'b0),
        .correctable(2'd0),.rejected_poison(2'b0),.fatal_error(2'd0),.old_post(1'b0));

    task automatic pending(input bit issued, busy);
        #1;
        if ({csr_rdata[21],transactions_pending}!=={issued,busy})
            $fatal(1,"TP/PM=%b%b expected %b%b",csr_rdata[21],transactions_pending,issued,busy);
    endtask
    task automatic issue(input int key, tag);
        req_cookie=key; req_valid=1; #1;
        if (!req_ready || req_error || !tx_valid[1] || tx_tlp[T+48+:8]!==tag[7:0])
            $fatal(1,"issue cookie %0d",key);
        @(negedge clk); req_valid=0;
        pending(1,1);
    endtask
    task automatic complete(input int tag, input logic [2:0] status);
        rx_tlp[2*T+:96]=completion_header(64'(tag)<<48,16'h0200,status,status==SC,4,0);
        rx_dwords[32:22]=status==SC ? 4 : 3;
        rx_tlp_valid=4; #1;
        if (!rx_ready[2]) $fatal(1,"completion blocked");
        @(negedge clk); rx_tlp_valid=0;
    endtask
    task automatic result(input int key, input logic [2:0] status);
        if ({rsp_valid,rsp_cookie,rsp_status}!=={1'b1,key[15:0],status})
            $fatal(1,"missing response cookie %0d",key);
    endtask
    always @(posedge clk)
        if (turn_off && transactions_pending && tx_valid[0]) $fatal(1,"premature PME_Turn_Off");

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
        turn_off=1; tick_us=1;
        repeat (8) begin
            pending(0,1);
            if (!tx_valid[1]) $fatal(1,"missing queued retry");
            @(negedge clk);
        end
        tick_us=0; tx_ready=7; pending(0,1);
        if (!tx_valid[1] || tx_tlp[T+48+:8]!==0) $fatal(1,"retry handshake");
        @(negedge clk); pending(1,1);
        tick_us=1; repeat (1000000-8) @(negedge clk); tick_us=0;
        @(negedge clk); result(10,TIMEOUT);
        pending(1,1); // The host has its result, but the retry is live.
        complete(0,SC); pending(0,0);
        if (rsp_valid || !tx_valid[0] || tx_tlp[63:56]!==8'h19) $fatal(1,"PM drain");
        $display("PASS Device Status 068h[21] and PM drain: DL_Down, CRS, concurrent Tag, live retry after host timeout");
        $finish;
    end
endmodule
