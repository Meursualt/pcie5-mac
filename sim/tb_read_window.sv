// One application return supplies every CplD of a page, even as RP MPS
// shrinks and grows. The first partial read requires both DW and RCB shifts.
module tb_read_window;
    import pcie_tlp_pkg::*;
    localparam int T=4096*8+160;
    localparam logic [63:0] BASE=64'h12_34567000;
    bit clk, rst_n, request, csr_write, mem_np_ready, mem_rsp_valid, mem_abort, cpl_ready;
    bit [31:0] csr_wdata;
    bit [127:0] hdr;
    bit [32767:0] mem_rdata;
    bit [9:0] tag;
    wire [31:0] csr_rdata;
    wire [2:0] tx_valid, rx_ready;
    wire [3*T-1:0] tx_tlp;
    wire [32:0] tx_dwords;
    wire [T-1:0] cpl=tx_tlp[2*T+:T];
    wire [3:0] errors, mem_np_first_be, mem_np_last_be;
    wire [63:0] mem_np_addr;
    wire [10:0] mem_np_len;
    wire mem_np_valid, mem_np_io, mem_np_write, mem_rsp_ready;
    int reads, replies;
    always #5 clk=!clk;
    pcie_tl #(.ROOT_PORT(1),.MAX_PAYLOAD(4096),.ROOT_ID(16'h0008)) rp(
        .clk,.rst_n,.link_up(rst_n),.dl_up(rst_n),.dl_active(rst_n),.tick_us(1'b0),.cpl_tick_us(1'b0),
        .state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd4),.outstanding(1'b0),.aspm_reject(1'b0),
        .csr_write,.csr_addr(12'h068),.csr_be(4'b0001),.csr_wdata,.csr_rdata,
        .req_valid(1'b0),.irq_valid(1'b0),.turn_off(1'b0),.correctable(2'd0),.rejected_poison(2'b0),.fatal_error(2'd0),
        .rx_tlp_valid({1'b0,request,1'b0}),.rx_tlp({T'(0),T'(hdr),T'(0)}),.rx_ready,
        .rx_dwords({11'd0,11'd4,11'd0}),.rx_np_upstream(1'b1),.rx_oversize(2'b0),.old_post(1'b0),
        .tx_valid,.tx_ready({cpl_ready,2'b11}),.tx_tlp,.tx_dwords,.errors,
        .mem_np_valid,.mem_np_ready,.mem_np_addr,.mem_np_len,.mem_np_first_be,.mem_np_last_be,
        .mem_np_io,.mem_np_write,.mem_rsp_valid,.mem_rsp_ready,.mem_abort,.mem_rdata);

    logic [T-1:0] held;
    bit stalled;
    always @(posedge clk) if (rst_n) begin
        if (|errors || (mem_np_valid && !mem_np_ready)) $fatal(1,"unexpected read or error");
        if (mem_np_valid && mem_np_ready) reads++;
        if (stalled && (!tx_valid[2] || cpl!==held)) $fatal(1,"CplD changed under backpressure");
        stalled=tx_valid[2] && !cpl_ready;
        if (stalled) held=cpl;
        if (tx_valid[2] && cpl_ready) replies++;
    end
    task automatic resize(input int code);
        csr_write=1; csr_wdata=code<<5;
        @(negedge clk); csr_write=0;
        if (csr_rdata[7:5]!==code) $fatal(1,"MPS readback");
    endtask
    function automatic logic [31:0] value(input int dw);
        return {tag,22'd0}+dw*32'h01020305;
    endfunction
    task automatic fetch(input int start, words, input logic [7:0] enables,
                         input logic [9:0] id, input bit abort_read=0, full_cut=0);
        if (!rx_ready[1] || tx_valid[2]) $fatal(1,"previous read still active");
        tag=id;
        hdr=request_header(MRD,BASE+4*start,0,16'h0200,0,id[7:0],words,enables[3:0],enables[7:4]);
        {hdr[15],hdr[11]}=id[9:8];
        request=1; @(negedge clk); request=0;
        if (enables!=0) begin
            if (!mem_np_valid || mem_np_addr!==BASE+4*start || mem_np_len!==words ||
                mem_np_write || mem_np_io || {mem_np_last_be,mem_np_first_be}!==enables)
                $fatal(1,"application read at %h, %0d DW",mem_np_addr,mem_np_len);
            mem_np_ready=1; @(negedge clk); mem_np_ready=0;
            if (!full_cut) resize(4);
            if (!mem_rsp_ready) $fatal(1,"application response");
            for (int i=0;i<words;i++) mem_rdata[32*i+:32]=value(start+i);
            mem_rsp_valid=1; mem_abort=abort_read;
            if (full_cut) resize(0);
            else @(negedge clk);
            mem_rsp_valid=0; mem_abort=1; mem_rdata='1;
        end
    endtask
    task automatic packet(input int start, words, remaining, lower,
                          input int new_mps=-1, input bit same_edge=0);
        while (!tx_valid[2]) @(negedge clk);
        if (tx_dwords[32:22]!==words+3 || {cpl[17:16],cpl[31:24]}!==words ||
            cpl[7:0]!==(words ? CPLD : CPL) || cpl[55:52]!=={words ? SC : CA,1'b0} ||
            cpl[47:32]!==16'h0800 || cpl[79:64]!==16'h0002 ||
            {cpl[15],cpl[11],cpl[87:80]}!==tag || {cpl[51:48],cpl[63:56]}!==remaining[11:0] ||
            cpl[94:88]!==lower) $fatal(1,"DW %0d header %h, expected %0d DW",start,cpl[95:0],words);
        if (hdr[59:56]==0 && cpl[127:96]!==0) $fatal(1,"nonzero empty read");
        if (hdr[59:56]!=0) for (int i=0;i<words;i++)
            if (cpl[96+32*i+:32]!==value(start+i)) $fatal(1,"data DW %0d",start+i);
        @(negedge clk);
        cpl_ready=same_edge;
        if (new_mps>=0) resize(new_mps);
        if (!same_edge) begin cpl_ready=1; @(negedge clk); end
        cpl_ready=0;
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        resize(5);
        fetch(1,1023,8'h7e,10'h19a);
        packet(1,511,4090,5,0);
        packet(512,32,2047,0);
        resize(3); // Increase to 1024 while the second payload is shifting out.
        packet(544,256,1919,0);
        packet(800,224,895,0);

        resize(5);
        fetch(0,1024,8'hff,10'h29a);
        packet(0,512,4096,0,0,1);
        packet(512,32,2048,0,5);
        packet(544,480,1920,0);

        fetch(1,1023,8'h7e,10'h39a,1);
        packet(1,0,4090,5);
        fetch(1023,1,0,10'h09a);
        packet(1023,1,1,124);
        // Single DW and aligned QW reads permit non-contiguous byte enables.
        fetch(1022,2,8'ha5,10'h151);
        packet(1022,2,8,120);
        fetch(1023,1,8'h0a,10'h152);
        packet(1023,1,3,125);
        fetch(1023,1,8'h04,10'h154);
        packet(1023,1,1,126);

        resize(5);
        fetch(0,1024,8'hff,10'h153,0,1);
        for (int i=0;i<1024;i+=32) packet(i,32,4096-4*i,0);
        if (reads!=7 || replies!=44 || !rx_ready[1] || tx_valid[2] || mem_np_valid)
            $fatal(1,"retirement: %0d reads, %0d replies",reads,replies);
        $display("PASS RP: 511/32/256/224 and 512/32/480 DW, 32 full segments, CA, sparse, single-byte and empty reads");
        $finish;
    end
    initial #5000 $fatal(1,"read timeout");
endmodule
