// A complete 132 B payload fits the queue but violates the programmed 128 B MPS.
// Check PCI parity separately from the one Malformed TLP report (6.2.7.1).
module tb_mps_parity #(parameter bit ROOT_PORT=0, parameter int PAYLOAD=256);
    import pcie_tlp_pkg::*;
    localparam int W=PAYLOAD*8, T=W+160;
    localparam logic [11:0] PCI=ROOT_PORT ? 12'h01c : 12'h004;
    localparam logic [15:0] EP_ID=16'h4228;
    bit clk, rst_n, csr_write, req_valid;
    bit [1:0] accept;
    always #5 clk=!clk;
    bit [T-1:0] packet;
    bit [10:0] size;
    bit [11:0] csr_addr;
    bit [31:0] csr_wdata;
    wire [3:0] csr_be=csr_addr==PCI && csr_wdata[31] ? 4'h8 : 4'hf;
    wire [31:0] csr_rdata;
    wire [POST_CFG_W-1:0] posted_cfg, rx_posted_cfg;
    wire [2:0] rx_tlp_valid, rx_ready, tx_valid;
    wire [3*T-1:0] rx_tlp, tx_tlp;
    wire [32:0] rx_dwords;
    wire [2:1] rx_oversize;
    wire [6:0] rx_cpl_level;
    wire [3:0] rx_cpl_prior, errors;
    wire req_ready, req_error, mem_p_valid, mem_np_valid, rsp_valid, rsp_last, d3hot, transactions_pending;
    wire [10:0] rsp_len;
    // On the EP the end of CplD can share a beat with a CfgWr0 clearing parity.
    wire [127:0] clear_hdr=request_header(CFG_WR,4,EP_ID,16'h100,0,8'h14,1,8,0);
    wire [T-1:0] clear_pkt=T'({32'h81000000,clear_hdr[95:0]});
    pcie_rx_queues #(.TLP_W(T),.NT(2),.ROOT_PORT(ROOT_PORT),.POST_CFG_W(POST_CFG_W),.CPL_DEPTH(64)) queues(
        .clk,.rst_n,.link_up(rst_n),.accept,.packets({clear_pkt,packet}),.sizes({11'd4,size}),.np_route(2'b0),
        .posted_cfg,.rx_posted_cfg,.valid(rx_tlp_valid),.ready(rx_ready),.data(rx_tlp),
        .dwords(rx_dwords),.rx_oversize,.rx_cpl_level,.rx_cpl_prior);
    pcie_tl #(.ROOT_PORT(ROOT_PORT),.MAX_PAYLOAD(PAYLOAD),.LANES(8)) tl(
        .clk,.rst_n,.tick_us(1'b0),.cpl_tick_us(1'b0),.state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd8),
        .link_up(rst_n),.dl_up(rst_n),.dl_active(rst_n),.outstanding(1'b0),.aspm_reject(1'b0),
        .tx_precode(1'b0),.feature_valid(1'b0),.remote_features(23'd0),.eq_status(12'd0),.eq_event(3'd0),
        .enhanced_rx(2'd0),.bw_event(2'd0),.gen2_deemphasis(1'b0),.retimers(2'd0),.lane_error(8'b0),
        .parity_error(8'b0),.first_parity_error(8'b0),.second_parity_error(8'b0),
        .trained_presets({8{15'h444}}),.margin_status({8{16'h9c38}}),.correctable(2'd0),.rejected_poison(2'b0),.fatal_error(2'd0),
        .posted_cfg,.rx_posted_cfg,.rx_np_upstream(1'b0),.old_post(1'b0),.rx_oversize,
        .rx_cpl_level,.rx_cpl_prior,.rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,
        .tx_ready(3'b111),.tx_valid,.tx_tlp,.csr_write,.csr_addr,.csr_be,.csr_wdata,.csr_rdata,
        .req_valid,.req_op(pcie_tlp_pkg::MRD),.req_addr(64'h200000),.req_len(11'd33),
        .req_target(16'd0),.req_cookie(16'd0),.req_first_be(4'hf),.req_last_be(4'hf),.req_data({W{1'b0}}),
        .req_ready,.req_error,.rsp_ready(1'b1),.rsp_valid,.rsp_last,.rsp_len,.transactions_pending,
        .mem_p_valid,.mem_p_ready(1'b1),.mem_np_valid,.mem_np_ready(1'b1),.mem_rsp_valid(1'b0),.mem_abort(1'b0),
        .mem_rdata({W{1'b0}}),.irq_valid(1'b0),.turn_off(1'b0),.errors,.d3hot);

    task automatic receive(input logic [127:0] header, input int dw, input bit fatal, clear=0);
        logic [2:0] expected;
        expected=header[7:0]==CPLD ? {1'b1,clear && !ROOT_PORT,1'b0} :
                 header[4:0]==0 ? 3'b001 : 3'b010;
        packet={{(T-128){1'b1}},header}; size=dw; accept={clear && !ROOT_PORT,1'b1};
        @(negedge clk); accept=0;
        if (clear && ROOT_PORT) begin
            csr_addr=PCI; csr_wdata=32'h81000000; csr_write=1;
        end
        if ((rx_tlp_valid & rx_ready)!==expected || errors!==(fatal ? 4 : 0) || mem_p_valid!==0 || mem_np_valid!==0)
            $fatal(1,"RX %h errors=%h",header[7:0],errors);
        @(negedge clk); csr_write=0;
        if (clear && !ROOT_PORT && tx_tlp[2*T+:96]!==completion_header(clear_hdr[63:0],EP_ID,SC,0,4,0))
            $fatal(1,"simultaneous W1C");
        if (fatal && (rsp_valid!==0 || tx_valid!==(ROOT_PORT ? 0 : clear ? 5 : 1) ||
            (!ROOT_PORT && tx_tlp[127:0]!==message_header(EP_ID,0,8'h33))))
            $fatal(1,"Malformed packet disposition");
    endtask

    task automatic access(input bit wr, input logic [11:0] off, input logic [31:0] value,
                          input logic [31:0] mask='1);
        logic [127:0] h;
        logic [31:0] data;
        if (ROOT_PORT) begin
            csr_addr=off; csr_write=wr; csr_wdata=value;
            @(negedge clk); csr_write=0; data=csr_rdata;
        end else begin
            h=request_header(wr ? CFG_WR : CFG_RD,off,EP_ID,16'h100,0,8'h13,1,wr && off==PCI && value[31] ? 8 : 15,0);
            receive({value,h[95:0]},wr ? 4 : 3,0);
            if (tx_valid!==4 || tx_tlp[2*T+:96]!==completion_header(h[63:0],EP_ID,SC,!wr,4,0))
                $fatal(1,"config %h",off);
            data=tx_tlp[2*T+96+:32];
            @(negedge clk);
        end
        if (!wr && (data & mask)!==value) $fatal(1,"CSR %h got %h expected %h mask %h",off,data,value,mask);
    endtask

    task automatic status(input logic [7:0] parity);
        access(0,'h068,'h4100e,32'h000fffff);
        access(0,PCI,{parity,24'd0},32'h81000000);
        access(1,PCI,32'h81000000);
        access(0,PCI,0,32'h81000000);
        access(1,'h068,'h4100e);
        access(0,'h068,'h100e,32'h000fffff);
    endtask

    logic [127:0] h;
    logic [63:0] req;
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        access(1,'h004,6);
        if (ROOT_PORT) access(1,'h020,'h00200020);
        access(1,'h068,'h100e);
        access(1,'h044,3);
        if (d3hot!==1) $fatal(1,"D3hot");
        h=request_header(MWR,0,0,16'h100,0,0,33,15,15);
        receive(h,36,1); status(0);
        h[22]=1;
        receive(h,35,1); status(0);  // truncated
        receive(h,36,1); status('h80);
        // A 4-DW MWr and a 3-DW IOWr with digest each fill 37 DW.
        h=request_header(MWR,64'h1_00000000,0,16'h100,0,0,33,15,15);
        h[22]=1; receive(h,37,1); status('h80);
        h=request_header(IO_WR,0,0,16'h100,0,0,33,15,15);
        h[23:22]=3; // The NP write is malformed. Only a complete TLP sets parity.
        receive(h,36,1); status(0);
        receive(h,37,1); status('h80);
        access(1,'h044,0);
        req_valid=1;
        @(posedge clk);
        if ({req_ready,req_error,tx_valid}!==5'b10010) $fatal(1,"MRd");
        req=tx_tlp[T+:64];
        @(negedge clk); req_valid=0;
        h=completion_header(req,16'h100,SC,33,132,0);
        h[22]=1;
        receive(h,36,1); status('h80);
        if (ROOT_PORT) access(1,'h03c,'h10000);
        else access(1,'h004,'h46);
        receive(h,36,1,1); status('h81);
        if (ROOT_PORT) access(0,12'h01c,32'h000001f1,32'h0000ffff);
        else access(0,12'h004,32'h46,32'hffff);
        // The bad Completion did not retire the Tag. Finish with two legal fragments.
        receive(completion_header(req,16'h100,SC,32,132,0),35,0);
        if ({rsp_valid,rsp_last,rsp_len,transactions_pending}!=={2'b10,11'd32,1'b1}) $fatal(1,"first");
        receive(completion_header(req,16'h100,SC,1,4,0),4,0);
        if ({rsp_valid,rsp_last,rsp_len,transactions_pending}!=={2'b11,11'd1,1'b0}) $fatal(1,"last");
        $display("PASS MPS parity P/NP/Cpl D3hot and split CplD ROOT_PORT=%b MAX=%0d",ROOT_PORT,PAYLOAD);
        $finish;
    end
endmodule
