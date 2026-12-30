// RP receive queue and completer. An upstream I/O write from a legacy
// endpoint still owes its host response after two link losses.
module tb_io_drain;
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit clk, rst_n, up, csr_write, mem_rsp_valid, mem_abort;
    wire [31:0] csr_rdata;
    wire [3:0] mem_np_first_be, mem_np_last_be;
    wire [1023:0] mem_p_data;
    bit [11:0] csr_addr;
    bit [31:0] csr_wdata;
    bit [1:0] accept;
    bit [21:0] sizes;
    bit [2*T-1:0] packets;
    wire [2:0] rx_tlp_valid, rx_ready, tx_valid;
    wire [32:0] rx_dwords, tx_dwords;
    wire [2:1] rx_oversize;
    wire [3*T-1:0] rx_tlp, tx_tlp;
    wire [3:0] errors;
    wire [63:0] mem_np_addr;
    wire [10:0] mem_np_len;
    wire [31:0] mem_np_wdata;
    wire mem_p_valid, mem_np_valid, mem_np_io, mem_np_write, mem_rsp_ready;
    wire overflow, malformed;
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
        .clk,.rst_n,.link_up(up),.rx_oversize,.accept,.np_route,.packets,.sizes,
        .valid(rx_tlp_valid),.ready(rx_ready),.data(rx_tlp),.dwords(rx_dwords),
        .overflow,.malformed_tlp(malformed));
    pcie_tl #(.RX_DEPTH(4),.ROOT_PORT(1),.LANES(1)) rp(
        .posted_cfg,.io_cfg,.rx_posted_cfg,.rx_np_upstream,.old_post,.rx_cpl_prior,.rx_cpl_level,
        .clk,.rst_n,.aspm_reject(1'b0),.tick_us(1'b0),.cpl_tick_us(1'b0),.link_up(up),.dl_active(up),.dl_up(up),.outstanding(1'b0),
        .state(up ? pcie_pkg::L0 : pcie_pkg::DET_QUIET),.gen(3'd5),.link_width(5'd1),.tx_precode(1'b0),.feature_valid(1'b0),
        .eq_status(12'hfff),.retimers(2'b0),.remote_features(23'd0),.lane_error(1'b0),
        .eq_event(3'd0),.enhanced_rx(2'd0),.bw_event(2'd0),.gen2_deemphasis(1'b0),
        .parity_error(1'b0),.first_parity_error(1'b0),.second_parity_error(1'b0),
        .trained_presets(15'h0444),.margin_status(16'd0),.correctable(2'b0),.rejected_poison(2'b0),.fatal_error(2'b0),
        .tx_valid,.tx_ready(3'b111),.tx_tlp,.tx_dwords,.rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,.rx_oversize,
        .csr_write,.csr_addr,.csr_be(4'hf),.csr_wdata,.csr_rdata,.req_valid(1'b0),.req_op(pcie_tlp_pkg::CFG_RD),
        .req_addr(64'h044),.req_target(16'h0100),.req_cookie(16'd0),.req_len(11'd1),
        .req_first_be(4'hf),.req_last_be(4'h0),.req_data(1024'd0),
        .mem_p_valid,.mem_p_ready(1'b1),.mem_p_data,.mem_np_valid,.mem_np_ready(1'b1),.mem_np_addr,.mem_np_len,
        .mem_np_io,.mem_np_write,.mem_np_wdata,.mem_np_first_be,.mem_np_last_be,
        .mem_rsp_valid,.mem_rsp_ready,
        .mem_abort,.mem_rdata(mem_abort ? 1024'hdeadbeef : 1024'h12345678),.irq_valid(1'b0),.turn_off(1'b0),.errors);
    wire [127:0] cpl=tx_tlp[2*T+:128];
    wire [127:0] denied=request_header(MRD,64'h104,0,16'h0100,0,8'h0a,1,15,0);
    wire [127:0] allowed=request_header(MRD,64'h208,0,16'h0100,0,8'h0b,1,15,0);
    int accesses, replies, posts;
    always @(posedge clk) if (rst_n) begin
        if (overflow || malformed || |errors) $fatal(1,"DL or TL error");
        if (mem_p_valid) begin
            if (mem_p_data[31:0]!==32'hcafefeed) $fatal(1,"Posted payload");
            posts++;
        end
        if (mem_np_valid) begin
            if (mem_np_len!==1 || mem_np_last_be!==0) $fatal(1,"host command size");
            case (accesses)
                0: if (!mem_np_io || !mem_np_write || mem_np_addr!==64'h1234 ||
                       mem_np_first_be!==5 || mem_np_wdata!==32'h11223344) $fatal(1,"I/O write");
                1: if (replies!=1 || mem_np_io || mem_np_write || mem_np_addr!==64'h208 ||
                       mem_np_first_be!==15) $fatal(1,"unexpected host access");
                default: $fatal(1,"repeated host side effect");
            endcase
            accesses++;
        end
        if (tx_valid[2]) begin
            case (replies)
                0: if (tx_dwords[32:22]!==3 || cpl[95:0]!==completion_header(denied[63:0],0,UR,0,4,4))
                    $fatal(1,"D3hot read Completion %h",cpl);
                1: if (tx_dwords[32:22]!==4 || cpl!=={32'h12345678,completion_header(allowed[63:0],0,SC,1,4,8)})
                    $fatal(1,"D0 read Completion %h",cpl);
                default: $fatal(1,"extra Completion");
            endcase
            replies++;
        end
    end
    task automatic write_csr(input logic [11:0] offset, input logic [31:0] value);
        csr_addr=offset; csr_wdata=value; csr_write=1;
        @(negedge clk); csr_write=0;
    endtask
    task automatic respond(input bit aborting);
        mem_abort=aborting; mem_rsp_valid=1;
        do @(posedge clk); while (mem_rsp_ready!==1'b1);
        @(negedge clk); mem_rsp_valid=0; mem_abort=0;
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1; up=1;
        write_csr(4,4);
        packets[0+:128]=request_header(IO_WR,64'h1234,0,16'h0100,0,8'h0a,1,5,0);
        packets[96+:32]=32'h11223344;
        sizes=4; accept=1; @(negedge clk); accept=0;
        while (accesses==0) @(negedge clk);
        // The host has accepted exactly one write. Withhold its CA across
        // both DL_Down intervals, keeping the RP out of fundamental reset.
        repeat(2) begin
            up=0; repeat(2) @(negedge clk);
            up=1; repeat(2) @(negedge clk);
        end
        write_csr(12'h044,3);
        // The first read sees D3hot at enqueue. The D0 write takes effect
        // for the next pair, including a Posted write behind the blocked NP.
        packets[0+:128]=denied;
        sizes=3; accept=1;
        write_csr(12'h044,0);
        packets[0+:128]=allowed;
        packets[T+:128]=request_header(MWR,64'h300,0,16'h0100,0,0,1,15,0);
        packets[T+96+:32]=32'hcafefeed;
        sizes={11'd4,11'd3}; accept=3; @(negedge clk); accept=0;
        @(negedge clk);
        if (posts!=1 || accesses!=1 || replies!=0) $fatal(1,"pending old reply");
        csr_addr=12'h01c;
        respond(1);
        if (csr_rdata[27]!==0) $fatal(1,"stale Signaled Target Abort");
        while (accesses<2) @(negedge clk);
        respond(0);
        repeat(3) @(negedge clk);
        if (posts!=1 || replies!=2 || |rx_tlp_valid || mem_rsp_ready || csr_rdata[27]!==0)
            $fatal(1,"RP drain");
        $display("PASS RP I/O write across two link losses, stale CA, D3hot UR and D0 traffic");
        $finish;
    end
    initial #1000 $fatal(1,"missing command or Completion");
endmodule
