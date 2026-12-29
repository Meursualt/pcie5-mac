// Lower RP MPS during application backpressure (0), on acceptance (1),
// while waiting for data then holding a CplD (2), when accepting data (3),
// or while waiting for data then on the next header formation edge (4).
// At data return also try a masked (5), above-capability (6) or reserved (7) write.
module tb_read_buffered #(parameter int CHANGE=0);
    import pcie_tlp_pkg::*;
    localparam int T=512*8+160;
    localparam logic [63:0] BASE=64'h1_40000000;
    bit clk, rst_n, request, csr_write, mem_np_ready, mem_rsp_valid, cpl_ready;
    bit [31:0] csr_wdata;
    bit [3:0] csr_be=1;
    bit [127:0] header;
    bit [4095:0] mem_rdata;
    wire [31:0] csr_rdata;
    wire [2:0] rx_ready, tx_valid;
    wire [3*T-1:0] tx_tlp;
    wire [32:0] tx_dwords;
    wire [T-1:0] cpl=tx_tlp[2*T+:T];
    wire [3:0] errors, mem_np_first_be, mem_np_last_be;
    wire mem_np_valid, mem_np_io, mem_np_write, mem_rsp_ready;
    wire [63:0] mem_np_addr;
    wire [10:0] mem_np_len;
    int reads;
    always #5 clk=!clk;
    pcie_tl #(.ROOT_PORT(1),.MAX_PAYLOAD(512),.ROOT_ID(16'h0008)) rp(
        .clk,.rst_n,.link_up(rst_n),.dl_up(rst_n),.dl_active(rst_n),.tick_us(1'b0),.cpl_tick_us(1'b0),
        .state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd4),.outstanding(1'b0),.aspm_reject(1'b0),
        .csr_write,.csr_addr(12'h068),.csr_be,.csr_wdata,.csr_rdata,
        .req_valid(1'b0),.irq_valid(1'b0),.turn_off(1'b0),.correctable(2'd0),.rejected_poison(2'b0),.fatal_error(2'd0),
        .rx_tlp_valid({1'b0,request,1'b0}),.rx_tlp({T'(0),T'(header),T'(0)}),.rx_ready,
        .rx_dwords({11'd0,11'd4,11'd0}),.rx_np_upstream(1'b1),.rx_oversize(2'b0),.old_post(1'b0),
        .tx_valid,.tx_ready({cpl_ready,2'b11}),.tx_tlp,.tx_dwords,.errors,
        .mem_np_valid,.mem_np_ready,.mem_np_addr,.mem_np_len,.mem_np_first_be,.mem_np_last_be,
        .mem_np_io,.mem_np_write,.mem_rsp_valid,.mem_rsp_ready,.mem_abort(1'b0),.mem_rdata);

    // One 388-byte fetch covers [124,512). Only a partial DW remains.
    always @(posedge clk) if (rst_n) begin
        if (|errors) $fatal(1,"RP errors %b",errors);
        if (mem_np_valid) begin
            if (reads>=2 || mem_np_io || mem_np_write || mem_np_addr!==BASE+(reads ? 512 : 124) ||
                mem_np_len!==(reads ? 1 : 97) ||
                {mem_np_last_be,mem_np_first_be}!==(reads ? 8'h03 : 8'hfc))
                $fatal(1,"read %0d at %h, %0d DW",reads,mem_np_addr,mem_np_len);
            if (mem_np_ready) reads++;
        end
    end
    task automatic resize(input int code);
        csr_wdata=code<<5; csr_write=1;
        @(negedge clk); csr_write=0;
        if (csr_rdata[7:5]!==code) $fatal(1,"Device Control MPS");
    endtask
    task automatic fetch(input int start, words);
        while (!mem_np_valid) @(negedge clk);
        if (start==124 && CHANGE==0) resize(0);
        if (!mem_np_valid) $fatal(1,"read withdrawn");
        mem_np_ready=1;
        if (start==124 && CHANGE==1) resize(0);
        else @(negedge clk);
        mem_np_ready=0;
        if (start==124 && (CHANGE==2 || CHANGE==4)) resize(1);
        // Shrink the live limit below the fetched length. An illegal bypass
        // would now emit the full buffer even if the CSR itself stayed correct.
        if (start==124 && CHANGE>=6) resize(0);
        if (!mem_rsp_ready) $fatal(1,"missing read response handshake");
        for (int i=0;i<words;i++) mem_rdata[32*i+:32]=32'h76540000+start+4*i;
        mem_rsp_valid=1;
        if (start==124 && CHANGE==3) resize(0);
        else if (start==124 && CHANGE>=5) begin
            csr_be=CHANGE==5 ? 2 : 1;
            csr_wdata=(CHANGE==5 ? 0 : CHANGE==6 ? 3 : 7)<<5;
            csr_write=1; @(negedge clk); csr_write=0;
            if (csr_rdata[7:5]!==(CHANGE==5 ? 2 : 0)) $fatal(1,"ignored MPS write");
        end else @(negedge clk);
        mem_rsp_valid=0; mem_rdata='1;
    endtask
    task automatic fragment(input int start, words, remaining);
        logic [T-1:0] held;
        while (!tx_valid[2]) @(negedge clk);
        held=cpl;
        if (tx_dwords[32:22]!==words+3 || {cpl[17:16],cpl[31:24]}!==words)
            $fatal(1,"offset %0d expected %0d DW, got %0d",start,words,tx_dwords[32:22]-3);
        if (cpl[7:0]!==CPLD || cpl[55:52]!=={SC,1'b0} || cpl[47:32]!==16'h0800 ||
            cpl[79:64]!==16'h0002 || {cpl[15],cpl[11],cpl[87:80]}!==10'h3a5 ||
            {cpl[51:48],cpl[63:56]}!==remaining || cpl[94:88]!==(start==124 ? 126 : 0))
            $fatal(1,"CplD at %0d: %h",start,cpl[95:0]);
        for (int i=0;i<words;i++)
            if (cpl[96+32*i+:32]!==32'h76540000+start+4*i) $fatal(1,"byte offset %0d",start+4*i);
        if (start==124 && CHANGE==2) resize(0);
        @(negedge clk);
        if (!tx_valid[2] || cpl!==held || tx_dwords[32:22]!==words+3) $fatal(1,"CplD changed");
        cpl_ready=1; @(negedge clk); cpl_ready=0;
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        resize(2);
        header=request_header(MRD,BASE+124,0,16'h0200,0,8'ha5,98,12,3);
        header[15]=1; header[11]=1;
        request=1; @(negedge clk); request=0;
        fetch(124,97);
        if (CHANGE==5) fragment(124,97,388);
        else if (CHANGE==2 || CHANGE==4) begin
            fragment(124,33,388);
            if (CHANGE==4) begin
                // Shift one 128-byte group and one DW, then form a new header.
                repeat (2) @(negedge clk);
                resize(0);
            end
        end
        else begin
            fragment(124,1,388);
            fragment(128,32,386);
        end
        if (CHANGE!=5) begin
            fragment(256,32,258);
            fragment(384,32,130);
        end
        fetch(512,1);
        fragment(512,1,2);
        if (reads!=2 || !rx_ready[1] || mem_np_valid || tx_valid[2]) $fatal(1,"read retirement");
        $display("PASS RP buffered CplD CHANGE=%0d: two application reads, 388 enabled bytes",CHANGE);
        $finish;
    end
    initial #1500 $fatal(1,"stalled read");
endmodule
