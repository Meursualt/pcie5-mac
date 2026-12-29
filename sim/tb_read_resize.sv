// Retire the first CplD either with or after a write to RP Device Control.
// End the read on a partial DW and check the actual EP response stream.
module tb_read_resize #(parameter bit SAME_EDGE=0, RCB_128=1);
    import pcie_tlp_pkg::*;
    localparam int T=256*8+160;
    bit clk, rst_n, csr_write, req_valid, release_cpl;
    bit [31:0] csr_wdata;
    wire [31:0] csr_rdata;
    wire [2:0] tx_valid, rx_ready;
    wire [3*T-1:0] tx_tlp;
    wire [32:0] tx_dwords;
    wire [1:0] issued;
    wire [2*T-1:0] requests;
    wire [21:0] sizes;
    wire [3:0] errors, mem_np_first_be, mem_np_last_be;
    wire mem_np_valid, mem_rsp_ready, req_ready, req_error, cpl_ready;
    wire malformed_cpl, unexpected_cpl, rsp_valid, rsp_last, transactions_pending;
    wire [63:0] mem_np_addr;
    wire [10:0] mem_np_len, rsp_len;
    wire [12:0] rsp_byte_count;
    wire [6:0] rsp_lower;
    wire [2:0] rsp_status;
    bit [2047:0] mem_rdata;
    wire [2047:0] rsp_data;
    always #5 clk=!clk;
    pcie_requester #(.MAX_PAYLOAD(256)) ep(
        .clk,.rst_n,.dl_up(rst_n),.dl_active(rst_n),.tick_us(1'b0),.cpl_tick_us(1'b0),
        .bdf(16'h0100),.bus_master(1'b1),.d3hot(1'b0),.timeout_disable(1'b0),.rcb_128(RCB_128),
        .mps(3'd1),.mrrs(3'd2),.req_valid,.req_ready,.req_error,.req_op(pcie_tlp_pkg::MRD),
        .req_addr(64'h4000007c),.req_len(11'd98),.req_first_be(4'hc),.req_last_be(4'h3),
        .tx_valid(issued),.tx_ready(rx_ready[1:0]),.tx_tlp(requests),.tx_len(sizes),
        .rx_cpl_level(7'd0),.rx_cpl_prior(4'd0),.rx_post_pop(1'b0),
        .cpl_valid(tx_valid[2] && release_cpl),.cpl_ready,.cpl(tx_tlp[2*T+:T]),
        .cpl_len(tx_dwords[32:22]),.cpl_oversize(1'b0),.malformed_cpl,.unexpected_cpl,
        .rsp_valid,.rsp_ready(1'b1),.rsp_data,.rsp_len,.rsp_last,.rsp_byte_count,.rsp_lower,
        .rsp_status,.transactions_pending);
    pcie_tl #(.ROOT_PORT(1),.MAX_PAYLOAD(256)) rp(
        .clk,.rst_n,.link_up(rst_n),.dl_up(rst_n),.dl_active(rst_n),.tick_us(1'b0),.cpl_tick_us(1'b0),
        .state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd4),.outstanding(1'b0),.aspm_reject(1'b0),
        .csr_write,.csr_addr(12'h068),.csr_be(4'b0001),.csr_wdata,.csr_rdata,
        .req_valid(1'b0),.irq_valid(1'b0),.turn_off(1'b0),.correctable(2'd0),.rejected_poison(2'b0),.fatal_error(2'd0),
        .rx_tlp_valid({1'b0,issued}),.rx_tlp({T'(0),requests}),.rx_dwords({11'd0,sizes}),.rx_ready,
        .rx_np_upstream(1'b1),.rx_oversize(2'b0),.old_post(1'b0),.errors,
        .tx_valid,.tx_ready({release_cpl && cpl_ready,2'b11}),.tx_tlp,.tx_dwords,
        .mem_np_valid,.mem_np_ready(1'b1),.mem_np_len,.mem_np_addr,.mem_np_first_be,.mem_np_last_be,
        .mem_rsp_valid(1'b1),.mem_rsp_ready,.mem_abort(1'b0),.mem_rdata);
    always @(posedge clk) if (rst_n && (|errors || malformed_cpl || unexpected_cpl || req_error))
        $fatal(1,"unexpected transaction error");

    task automatic fragment(input int offset, words, remaining, lower, input bit last);
        if (!mem_np_valid || mem_np_addr!==64'h40000000+offset || mem_np_len!==words ||
            mem_np_first_be!==(last ? 3 : offset==124 ? 12 : 15) || mem_np_last_be!==(last ? 0 : 15))
            $fatal(1,"at %0d expected %0d DW, got %0d",offset,words,mem_np_len);
        @(negedge clk);
        if (!mem_rsp_ready) $fatal(1,"memory handshake");
        for (int i=0;i<words;i++) mem_rdata[32*i+:32]=offset+4*i;
        @(negedge clk);
        if (!tx_valid[2] || tx_dwords[32:22]!==words+3) $fatal(1,"RP Completion size");
        if (offset==124) begin
            csr_wdata=0; csr_write=1;
            if (!SAME_EDGE) begin
                @(negedge clk); csr_write=0;
                if (!tx_valid[2] || csr_rdata[7:5]!==0) $fatal(1,"stalled CplD or MPS write");
            end
            release_cpl=1;
        end
        @(negedge clk); csr_write=0;
        if (csr_rdata[7:5]!==0 || !rsp_valid || rsp_len!==words || rsp_status!==SC ||
            rsp_byte_count!==remaining || rsp_lower!==lower || rsp_last!==last)
            $fatal(1,"EP response at %0d",offset);
        for (int i=0;i<words;i++)
            if (rsp_data[32*i+:32]!==offset+4*i) $fatal(1,"EP data at %0d",offset+4*i);
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        csr_write=1; csr_wdata='h20; @(negedge clk); csr_write=0;
        req_valid=1; #1;
        if (csr_rdata[7:5]!==1 || !req_ready || !issued[1]) $fatal(1,"EP read");
        @(negedge clk); req_valid=0;
        fragment(124,33,388,126,0);
        fragment(256,32,258,0,0);
        fragment(384,32,130,0,0);
        fragment(512,1,2,0,1);
        @(negedge clk);
        if (transactions_pending || rsp_valid || mem_np_valid || tx_valid[2] || !rx_ready[1])
            $fatal(1,"read not retired");
        $display("PASS RP MPS 256 to 128, same edge %b, EP RCB128 %b: 132/128/128/4 bytes",SAME_EDGE,RCB_128);
        $finish;
    end
    initial #1000 $fatal(1,"stalled read");
endmodule
