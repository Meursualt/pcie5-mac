// Base 5.0 section 5.3.3.3.1. A PMCSR read must make progress even
// when earlier PM_PME messages exceed local Root Status storage.
module tb_pme;
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit clk, rst_n, csr_write, req_valid, lost, pause;
    wire up=rst_n && !lost;
    wire [3:0] intx;
    wire mem_p_valid, turn_off_ack, posted_full;
    bit [11:0] csr_addr;
    bit [31:0] csr_wdata;
    bit [1:0] accept;
    bit [2*T-1:0] packets;
    wire [31:0] csr_rdata;
    wire [2:0] rx_tlp_valid, rx_ready, tx_valid;
    wire [32:0] rx_dwords;
    wire [3*T-1:0] rx_tlp, tx_tlp;
    wire [3:0] errors;
    wire overflow, malformed, root_irq, req_ready, req_error, rsp_valid;
    wire [2:0] rsp_status;
    wire [1023:0] rsp_data;
    always #5 clk=!clk;
    wire [pcie_tlp_pkg::POST_CFG_W-1:0] posted_cfg, rx_posted_cfg;
    wire rx_np_upstream, old_post;
    wire [6:0] rx_cpl_level;
    wire [2:0] rx_cpl_prior;
    pcie_rx_queues #(.POST_CFG_W(pcie_tlp_pkg::POST_CFG_W),.ROOT_PORT(1),.NT(2),.DEPTH(4),.CPL_DEPTH(64)) fifo(
        .posted_cfg,.rx_posted_cfg,.rx_np_upstream,.old_post,.rx_cpl_level,.rx_cpl_prior,
        .clk,.rst_n,.link_up(up),.posted_full,.accept,.np_route(2'b0),.packets,.sizes({2{11'd4}}),
        .valid(rx_tlp_valid),.ready(rx_ready),.data(rx_tlp),.dwords(rx_dwords),
        .overflow,.malformed_tlp(malformed));
    pcie_tl #(.ROOT_PORT(1),.LANES(1),.RX_DEPTH(4)) rp(
        .posted_cfg,.io_cfg(),.rx_posted_cfg,.rx_np_upstream,.old_post,.rx_cpl_level,.rx_cpl_prior,
        .clk,.rst_n,.aspm_reject(1'b0),.tick_us(1'b0),.cpl_tick_us(1'b0),.link_up(up),.dl_active(up),.dl_up(up),.outstanding(1'b0),
        .state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd1),.tx_precode(1'b0),.feature_valid(1'b0),
        .eq_status(12'hfff),.retimers(2'b0),.remote_features(23'd0),.lane_error(1'b0),
        .eq_event(3'd0),.enhanced_rx(2'd0),.bw_event(2'd0),.gen2_deemphasis(1'b0),
        .parity_error(1'b0),.first_parity_error(1'b0),.second_parity_error(1'b0),
        .trained_presets(15'h0444),.margin_status(16'd0),.correctable(2'b0),.rejected_poison(2'b0),.fatal_error(2'b0),
        .tx_valid,.tx_ready(3'b111),.tx_tlp,.rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,
        .csr_write,.csr_addr,.csr_be(4'hf),.csr_wdata,.csr_rdata,.req_valid,.req_op(pcie_tlp_pkg::CFG_RD),
        .req_addr(64'h044),.req_target(16'h0100),.req_cookie(16'd0),.req_len(11'd1),
        .req_first_be(4'hf),.req_last_be(4'h0),.req_data(1024'd0),.req_ready,.req_error,
        .rsp_ready(1'b1),.rsp_valid,.rsp_status,.rsp_data,.mem_p_valid,.mem_p_ready(!pause),.mem_np_ready(1'b1),.mem_rsp_valid(1'b0),
        .mem_abort(1'b0),.mem_rdata(1024'd0),.irq_valid(1'b0),.turn_off(1'b0),.errors,.root_irq,.intx,.turn_off_ack);
    always @(posedge clk) if (rst_n && (overflow || malformed || |errors))
        $fatal(1,"unexpected DL or TL error");
    task automatic write_csr(input logic [11:0] offset,input logic [31:0] value);
        csr_addr=offset; csr_wdata=value; csr_write=1;
        @(negedge clk); csr_write=0;
    endtask
    initial begin
        logic [63:0] request;
        repeat(3) @(negedge clk); rst_n=1;
        write_csr(4,6); write_csr(12'h018,32'h00010100); write_csr(12'h07c,8);
        csr_addr=12'h080;
        packets[0+:128]=message_header(16'h0100,0,8'h18);
        packets[T+:128]=message_header(16'h0200,0,8'h18);
        accept=3; @(negedge clk); accept=0;
        repeat(2) @(negedge clk);
        if (!root_irq || csr_rdata!==32'h30100) $fatal(1,"PME status before read %h",csr_rdata);
        req_valid=1; #1;
        if (!req_ready || req_error || !tx_valid[1]) $fatal(1,"blocked PMCSR read");
        request=tx_tlp[T+:64]; @(negedge clk); req_valid=0;
        packets[0+:128]=message_header(16'h0300,0,8'h18);
        packets[T+:128]={32'h00008108,completion_header(request,16'h0100,SC,1,4,0)};
        accept=3; @(negedge clk); accept=0;
        // The PME retires on the same edge that checks the Completion.
        if (rx_tlp_valid!==5 || !rx_ready[0] || !rx_ready[2] || rx_cpl_prior!==1 || rsp_valid)
            $fatal(1,"overflow PME or PMCSR Completion stalled");
        @(negedge clk);
        if (rx_tlp_valid || !rsp_valid || rsp_status!=SC || rsp_data[31:0]!==32'h8108 || csr_rdata!==32'h30100)
            $fatal(1,"completion or retained requester ID");
        write_csr(12'h080,32'h10000);
        if (csr_rdata!==32'h10200) $fatal(1,"pending PME overwritten");
        write_csr(12'h080,32'h10000);
        if (root_irq || |csr_rdata[17:16]) $fatal(1,"overflow created phantom PME");
        // A later retry can now occupy the unblocked status register.
        accept=1; @(negedge clk); accept=0; @(negedge clk);
        if (!root_irq || csr_rdata!==32'h10300) $fatal(1,"PME retry lost");
        $display("PASS PM_PME overflow: ordered PMCSR read, retained IDs, release and retry");
        write_csr(12'h080,32'h10000);
        pause=1;
        packets[0+:128]=request_header(MWR,64'h40001000,0,16'h0100,0,0,1,15,0);
        packets[T+:128]=message_header(16'h0400,0,8'h18);
        accept=3; @(negedge clk);
        packets[0+:128]=message_header(16'h0400,0,8'h33);
        packets[T+:128]=message_header(16'h0400,4,8'h20);
        @(negedge clk); accept=0; lost=1;
        @(negedge clk);
        if (!mem_p_valid || !old_post || posted_full || root_irq)
            $fatal(1,"lost writes or premature event");
        pause=0;
        repeat(2) @(negedge clk);
        if (!root_irq || csr_rdata!==32'h10400) $fatal(1,"accepted PME lost on disconnect");
        csr_addr=12'h01c; @(negedge clk);
        if (!csr_rdata[30]) $fatal(1,"accepted ERR_FATAL lost on disconnect");
        // A stale virtual wire must stay low. A new wire in the next
        // packet must be delivered even though they share a queue.
        lost=0; accept=1;
        packets[0+:128]=message_header(16'h0100,4,8'h21);
        @(negedge clk); accept=0;
        if (intx || old_post) $fatal(1,"stale INTA reasserted");
        @(negedge clk);
        if (intx!==2) $fatal(1,"INTB after resume");
        pause=1; accept=3;
        packets[0+:128]=request_header(MWR,64'h40001000,0,16'h0100,0,0,1,15,0);
        packets[T+:128]=message_header(16'h0100,5,8'h1b);
        @(negedge clk); accept=0; lost=1;
        @(negedge clk); lost=0; pause=0;
        repeat(2) @(negedge clk);
        if (intx || turn_off_ack || old_post || rx_tlp_valid)
            $fatal(1,"stale acknowledgement");
        $display("PASS DL_Down: saved PME and ERR_FATAL, cleared INTx and ignored an old PME_TO_Ack");
        $finish;
    end
endmodule
