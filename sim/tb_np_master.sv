// Base 5.0 Table 7-3 and section 6.4. Hold a Posted write in front
// of four RP requests while software changes Bus Master Enable.
module tb_np_master;
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit clk, rst_n, csr_write, mem_p_ready;
    bit [11:0] csr_addr;
    bit [31:0] csr_wdata;
    bit [1:0] accept;
    bit [21:0] sizes;
    bit [2*T-1:0] packets;
    wire [2:0] rx_tlp_valid, rx_ready, tx_valid;
    wire [32:0] rx_dwords;
    wire [3*T-1:0] rx_tlp, tx_tlp;
    wire [3:0] errors;
    wire [63:0] mem_np_addr;
    wire [10:0] mem_np_len;
    wire [31:0] mem_np_wdata;
    wire mem_p_valid, mem_np_valid, mem_np_io, mem_np_write, mem_rsp_ready;
    wire overflow, malformed, posted_full;
    always #5 clk=!clk;
    wire [pcie_tlp_pkg::POST_CFG_W-1:0] posted_cfg, rx_posted_cfg;
    wire rx_np_upstream, old_post;
    wire [6:0] rx_cpl_level;
    wire [2:0] rx_cpl_prior;
    wire [41:0] io_cfg;
    wire [1:0] np_route;
    for (genvar i=0;i<2;i++)
        assign np_route[i]=pcie_tlp_pkg::upstream_np(packets[T*i+:128],posted_cfg,io_cfg);
    pcie_rx_queues #(.POST_CFG_W(pcie_tlp_pkg::POST_CFG_W),.ROOT_PORT(1),.NT(2),.DEPTH(4),.CPL_DEPTH(64)) fifo(
        .posted_cfg,.rx_posted_cfg,.rx_np_upstream,.old_post,.rx_cpl_prior,.rx_cpl_level,
        .clk,.rst_n,.link_up(rst_n),.posted_full,.accept,.np_route,.packets,.sizes,
        .valid(rx_tlp_valid),.ready(rx_ready),.data(rx_tlp),.dwords(rx_dwords),
        .overflow,.malformed_tlp(malformed));
    pcie_tl #(.RX_DEPTH(4),.ROOT_PORT(1),.LANES(1)) rp(
        .posted_cfg,.io_cfg,.rx_posted_cfg,.rx_np_upstream,.old_post,.rx_cpl_prior,.rx_cpl_level,
        .clk,.rst_n,.aspm_reject(1'b0),.tick_us(1'b0),.cpl_tick_us(1'b0),.link_up(rst_n),.dl_active(rst_n),.dl_up(rst_n),.outstanding(1'b0),
        .state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd1),.tx_precode(1'b0),.feature_valid(1'b0),
        .eq_status(12'hfff),.retimers(2'b0),.remote_features(23'd0),.lane_error(1'b0),
        .eq_event(3'd0),.enhanced_rx(2'd0),.bw_event(2'd0),.gen2_deemphasis(1'b0),
        .parity_error(1'b0),.first_parity_error(1'b0),.second_parity_error(1'b0),
        .trained_presets(15'h0444),.margin_status(16'd0),.correctable(2'b0),.rejected_poison(2'b0),.fatal_error(2'b0),
        .tx_valid,.tx_ready(3'b111),.tx_tlp,.rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,
        .csr_write,.csr_addr,.csr_be(4'hf),.csr_wdata,.req_valid(1'b0),.req_op(pcie_tlp_pkg::CFG_RD),
        .req_addr(64'h044),.req_target(16'h0100),.req_cookie(16'd0),.req_len(11'd1),
        .req_first_be(4'hf),.req_last_be(4'h0),.req_data(1024'd0),
        .mem_p_valid,.mem_p_ready,.mem_np_valid,.mem_np_ready(1'b1),.mem_np_addr,.mem_np_len,
        .mem_np_io,.mem_np_write,.mem_np_wdata,.mem_rsp_valid(1'b1),.mem_rsp_ready,
        .mem_abort(1'b0),.mem_rdata(1024'h12345678),.irq_valid(1'b0),.turn_off(1'b0),.errors);
    wire [127:0] cpl=tx_tlp[2*T+:128];
    int accesses, replies, posts;
    always @(posedge clk) if (rst_n) begin
        if (overflow || malformed || |errors) $fatal(1,"DL or TL error");
        if (mem_p_valid && mem_p_ready) posts++;
        if (mem_np_valid) begin
            if (posts!=1) $fatal(1,"passed the earlier write");
            case (accesses)
                0,1: if (mem_np_io || mem_np_write || mem_np_addr!==(accesses ? 128 : 124) ||
                         mem_np_len!==(accesses ? 32 : 1)) $fatal(1,"split read %0d",accesses);
                2: if (!mem_np_io || !mem_np_write || mem_np_addr!==64'h1000 ||
                       mem_np_wdata!==32'hcafefeed) $fatal(1,"I/O write");
                default: $fatal(1,"request received while disabled reached host");
            endcase
            accesses++;
        end
        if (tx_valid[2]) begin
            if (cpl[79:64]!==16'h0001) $fatal(1,"Requester ID");
            case (replies)
                0,1: if (cpl[87:80]!==8'h20 || cpl[55:53]!==SC || cpl[7:0]!==CPLD ||
                         cpl[31:24]!==(replies ? 32 : 1) || cpl[63:56]!==(replies ? 128 : 132) ||
                         cpl[94:88]!==(replies ? 0 : 124) || cpl[127:96]!==32'h12345678)
                         $fatal(1,"authorized read %0d %h",replies,cpl);
                2: if (cpl[87:80]!==8'h21 || cpl[55:53]!==SC || cpl[7:0]!==CPL)
                       $fatal(1,"authorized write %h",cpl);
                3,4: if (cpl[87:80]!==(replies==3 ? 8'h22 : 8'h23) || cpl[55:53]!==UR ||
                         cpl[7:0]!==CPL || cpl[63:56]!==(replies==3 ? 132 : 4) ||
                         cpl[94:88]!==(replies==3 ? 124 : 0)) $fatal(1,"missing UR %h",cpl);
                default: $fatal(1,"extra Completion");
            endcase
            replies++;
        end
    end
    task automatic master(input bit enable);
        csr_addr=4; csr_wdata=enable ? 4 : 0; csr_write=1;
        @(negedge clk); csr_write=0;
    endtask
    task automatic enqueue(input bit allowed);
        packets[0+:128]=request_header(MRD,124,0,16'h0100,0,allowed ? 8'h20 : 8'h22,33,15,15);
        packets[T+:128]=request_header(IO_WR,4096,0,16'h0100,0,allowed ? 8'h21 : 8'h23,1,15,0);
        packets[T+96+:32]=32'hcafefeed;
        sizes={11'd4,11'd3}; accept=3;
        @(negedge clk); accept=0;
        if (rx_tlp_valid!==1 || !mem_p_valid) $fatal(1,"Posted barrier");
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        master(1);
        packets[0+:128]=request_header(MWR,256,0,16'h0100,0,0,1,15,0);
        sizes=4; accept=1; @(negedge clk);
        enqueue(1);
        master(0);
        enqueue(0);
        mem_p_ready=1;
        // Re-enable before the second pair reaches the head.
        while (replies<2) @(negedge clk);
        master(1);
        while (replies<5) @(negedge clk);
        repeat(3) @(negedge clk);
        if (posts!=1 || accesses!=3 || rx_tlp_valid || mem_rsp_ready) $fatal(1,"drain");
        $display("PASS RP BME: split read + I/O write drained, two later UR, no host side effects");
        $finish;
    end
    initial #1000 $fatal(1,"missing Completion");
endmodule
