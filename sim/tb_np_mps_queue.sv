// A Configuration Write with a 64-DW payload is malformed regardless of
// MPS. The separate PCI parity check must still see the received poison.
module tb_np_mps_queue;
    import pcie_tlp_pkg::*;
    localparam int T=256*8+160;
    bit clk, rst_n, accept, csr_write, mem_rsp_valid;
    bit [11:0] csr_addr;
    bit [31:0] csr_wdata;
    bit [T-1:0] packets;
    bit [10:0] sizes;
    wire [31:0] csr_rdata;
    wire [POST_CFG_W-1:0] posted_cfg, rx_posted_cfg;
    wire [2:1] rx_oversize;
    wire [2:0] rx_tlp_valid, rx_ready, tx_valid, mps;
    wire [3*T-1:0] rx_tlp;
    wire [32:0] rx_dwords;
    wire [5:0] rx_cpl_level;
    wire [4:0] rx_cpl_prior;
    wire [3:0] errors;
    wire old_post, rx_np_upstream, mem_rsp_ready;
    always #5 clk=!clk;
    wire [41:0] io_cfg;
    wire np_route=pcie_tlp_pkg::upstream_np(packets[127:0],posted_cfg,io_cfg);
    pcie_rx_queues #(.ROOT_PORT(1),.DEPTH(16),.TLP_W(T),.POST_CFG_W(POST_CFG_W)) q(
        .clk,.rst_n,.link_up(rst_n),.accept,.np_route,.packets,.sizes,.posted_cfg,.rx_posted_cfg,.rx_oversize,
        .valid(rx_tlp_valid),.ready(rx_ready),.data(rx_tlp),.dwords(rx_dwords),
        .old_post,.rx_np_upstream,.rx_cpl_level,.rx_cpl_prior);
    pcie_tl #(.ROOT_PORT(1),.MAX_PAYLOAD(256),.RX_DEPTH(16),.CPL_DEPTH(32)) rp(
        .clk,.rst_n,.tick_us(1'b0),.cpl_tick_us(1'b0),.link_up(rst_n),.dl_up(rst_n),.dl_active(rst_n),
        .state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd4),.outstanding(1'b0),.aspm_reject(1'b0),
        .posted_cfg,.io_cfg,.rx_posted_cfg,.rx_oversize,.rx_np_upstream,.old_post,.rx_cpl_level,.rx_cpl_prior,
        .rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,.tx_valid,.tx_ready(3'b111),
        .csr_write,.csr_addr,.csr_wdata,.csr_rdata,.csr_be(4'hf),.req_valid(1'b0),.irq_valid(1'b0),
        .turn_off(1'b0),.correctable(2'd0),.rejected_poison(2'b0),.fatal_error(2'd0),.mps,.errors,
        .mem_np_ready(1'b1),.mem_rsp_valid,.mem_rsp_ready,.mem_abort(1'b0),.mem_rdata(2048'b0));
    int replies, faults;
    always @(posedge clk) if (rst_n) begin
        if (tx_valid[2]) replies++;
        if (|errors) begin
            if (errors!==4'b0100) $fatal(1,"wrong error %b",errors);
            faults++;
        end
    end
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        csr_write=1; csr_addr='h004; csr_wdata=6; @(negedge clk);
        csr_addr='h068; csr_wdata='h20; @(negedge clk); csr_write=0;
        accept=1; sizes=3; packets=request_header(MRD,'h200000,0,'h100,0,0,1,15,0);
        @(negedge clk); accept=0; wait(mem_rsp_ready); @(negedge clk);
        accept=1; sizes=67; packets=request_header(CFG_WR,'h004,0,'h100,0,1,64,15,0);
        packets[22]=1;
        @(negedge clk); accept=0;
        if (mps!==1 || !rx_tlp_valid[1] || rx_ready[1]) $fatal(1,"no queued NP");
        csr_write=1; csr_wdata=0; @(negedge clk); csr_write=0;
        csr_addr='h01c; mem_rsp_valid=1; @(negedge clk); mem_rsp_valid=0;
        repeat(4) @(negedge clk);
        if (mps!==0 || replies!=1 || faults!=1 || csr_rdata[31:24]!==8'h80)
            $fatal(1,"replies=%0d faults=%0d Secondary Status=%h",replies,faults,csr_rdata[31:16]);
        $display("PASS RP queued poisoned NP: one earlier read reply, malformed request and Detected Parity Error");
        $finish;
    end
    initial #1000 $fatal(1,"stalled");
endmodule
