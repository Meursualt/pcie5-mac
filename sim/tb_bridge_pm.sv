// Base 5.0 5.3.1. Exercise the host side of a non-D0 virtual bridge.
module tb_bridge_pm;
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit clk, rst_n, csr_write, req_valid, rsp_ready;
    bit [11:0] csr_addr;
    bit [31:0] csr_wdata;
    bit [3:0] csr_be;
    bit [63:0] req_addr;
    bit [2:0] req_op, rx_tlp_valid;
    bit [15:0] req_cookie, req_target;
    bit [3*T-1:0] rx_tlp;
    bit [32:0] rx_dwords;
    wire [3*T-1:0] tx_tlp;
    wire [2:0] tx_valid, rx_ready, rsp_status;
    wire [31:0] csr_rdata;
    wire [15:0] rsp_cookie;
    wire [10:0] rsp_len;
    wire [12:0] rsp_byte_count;
    wire [6:0] rsp_lower;
    wire rsp_last, rsp_poisoned;
    wire [1023:0] rsp_data;
    wire d3hot, transactions_pending, req_ready, req_error, rsp_valid;
    always #5 clk=!clk;
    pcie_tl #(.ROOT_PORT(1),.LANES(1)) rp(
        .clk,.rst_n,.tick_us(1'b0),.cpl_tick_us(1'b0),.dl_up(rst_n),.dl_active(rst_n),.link_up(rst_n),
        .state(pcie_pkg::L0),.gen(3'd5),.d3hot,.transactions_pending,
        .csr_addr,.csr_be,.csr_wdata,.csr_write,.csr_rdata,
        .req_valid,.req_ready,.req_error,.req_addr,.req_op,.req_target,.req_cookie,
        .req_len(11'd1),.req_data(1024'd0),.req_first_be(4'hf),.req_last_be(4'b0),
        .rsp_valid,.rsp_ready,.rsp_cookie,.rsp_len,.rsp_data,.rsp_status,
        .rsp_byte_count,.rsp_lower,.rsp_last,.rsp_poisoned,
        .tx_valid,.tx_tlp,.tx_ready(3'b111),.rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,
        .rx_cpl_prior('0),.rx_cpl_level(7'd0),.turn_off(1'b0),.aspm_reject(1'b0),.irq_valid(1'b0),
        .correctable(2'd0),.fatal_error(2'd0),.old_post(1'b0));
    task automatic wr(input logic [11:0] a,input logic [31:0] data,input logic [3:0] be);
        csr_addr=a; csr_wdata=data; csr_be=be; csr_write=1;
        @(negedge clk); csr_write=0;
    endtask
    task automatic request(input logic [2:0] op,input logic [63:0] a,
                           input bit reject,input logic [7:0] kind);
        req_cookie++; req_op=op; req_addr=a; req_valid=1; #1;
        if (req_ready!==1 || req_error!==reject || tx_valid!==(!d3hot && !reject ? 3'd2 : 3'd0) ||
            (tx_valid[1] && tx_tlp[T+:8]!==kind))
            $fatal(1,"D3=%b op=%d addr=%h ready=%b error=%b TX=%b",d3hot,op,a,req_ready,req_error,tx_valid);
        @(negedge clk); req_valid=0;
    endtask
    task automatic response(input logic [2:0] status,input logic [31:0] value,
                            input logic [6:0] lower=0,input logic [15:0] cookie=req_cookie);
        if ({rsp_valid,rsp_cookie,rsp_status,rsp_len,rsp_byte_count,rsp_lower,rsp_last,rsp_poisoned,rsp_data}
          !== {1'b1,cookie,status,11'(status==SC),13'd4,lower,1'b1,1'b0,992'b0,value}
            || transactions_pending!==0) $fatal(1,"bridge response %d",cookie);
        rsp_ready=1; @(negedge clk); rsp_ready=0;
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wr(12'h018,32'h00030200,7);
        wr(12'h01c,32'h1010,3);
        wr(12'h020,32'h80008000,15);
        wr(12'h024,32'h00100010,15);
        wr(12'h028,1,15);
        wr(12'h02c,1,15);
        wr(4,7,1);
        wr(12'h044,3,1);
        if (!d3hot || csr_rdata!==11) $fatal(1,"D3hot entry");
        req_target=16'h0308;
        request(CFG_RD,0,0,0); response(UR,'1);
        req_target=16'h0400;
        request(CFG_RD,0,1,0);
        req_target=16'h0200;
        request(CFG_WR,4,0,0); response(UR,0);
        request(MRD,32'h80000004,0,0); response(UR,0,4);
        request(MRD,64'h1_00100000,0,0); response(UR,0);
        request(MRD,64'h2_00100000,1,0);
        request(IO_RD,32'h1ffc,0,0); response(UR,0);
        request(IO_WR,32'h1000,0,0); response(UR,0);
        request(MWR,32'h80000000,1,0);
        request(MRD,32'h80100000,1,0);
        request(IO_RD,32'h2000,1,0);
        wr(12'h03c,32'h40000,4);
        request(IO_RD,32'h1100,1,0);
        wr(4,0,1);
        request(MRD,32'h80000000,1,0);
        request(IO_WR,32'h1000,1,0);
        if (rsp_valid || transactions_pending) $fatal(1,"disabled window allocated response");
        wr(4,7,1);
        wr(12'h044,32'h100,2);
        if (csr_rdata!==32'h10b) $fatal(1,"PME enable changed power state");
        wr(12'h044,0,1);
        if (d3hot || csr_rdata!==32'h108) $fatal(1,"D0 restore");
        // CRS retires a request on the wire. Its replacement is a new
        // request, while a previously issued read can still return data.
        request(CFG_RD,0,0,8'h04);
        request(MRD,32'h80000000,0,8'h00);
        rx_tlp[2*T+:96]=completion_header(0,16'h0200,CRS,0,4,0);
        rx_dwords[32:22]=3; rx_tlp_valid=4;
        wr(12'h044,3,1); rx_tlp_valid=0;
        // Keep the live read Completion and a new host request asserted
        // while the single response port retires the blocked retry.
        req_cookie++; req_valid=1; req_op=IO_RD; req_addr=32'h1000;
        rx_tlp[2*T+:128]={32'h12345678,completion_header(64'h1_0000_0000_0000,16'h0200,SC,1,4,0)};
        rx_dwords[32:22]=4; rx_tlp_valid=4; #1;
        if ({tx_valid,rx_ready[2],req_ready}!==0) $fatal(1,"CRS retried or port conflict");
        @(negedge clk);
        if ({tx_valid,rx_ready[2],req_ready}!==5'b00010) $fatal(1,"blocked return in D3hot");
        @(negedge clk); rx_tlp_valid=0;
        if ({tx_valid,req_ready,req_error}!==5'b00010) $fatal(1,"blocked local UR");
        @(negedge clk); req_valid=0;
        response(UR,'1,0,req_cookie-2);
        response(SC,32'h12345678,0,req_cookie-1);
        response(UR,0);
        if (rsp_valid) $fatal(1,"duplicate response");
        $display("PASS D3hot bridge: local UR, decode, byte enables, CRS and live Completion");
        $finish;
    end
endmodule
