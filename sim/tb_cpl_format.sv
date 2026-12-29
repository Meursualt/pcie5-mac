// Base 5.0 2.3.2, 6.2.3.2.3. Distinguish a bad packet from an old reply.
module tb_cpl_format;
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit clk, rst_n, csr_write, req_valid, rx_valid, tx_ready;
    bit [11:0] csr_addr;
    bit [31:0] csr_wdata;
    bit [95:0] h;
    wire [31:0] csr_rdata;
    wire [3*T-1:0] tx_tlp;
    wire [2:0] tx_valid, rx_ready, rsp_status;
    wire [3:0] errors;
    wire [15:0] rsp_cookie;
    wire [1023:0] rsp_data;
    wire [10:0] rsp_len;
    wire transactions_pending, req_ready, req_error, rsp_valid;
    always #5 clk=!clk;
    pcie_tl #(.ROOT_PORT(1),.LANES(1),.TAGS(2)) rp(
        .clk,.rst_n,.tick_us(1'b0),.cpl_tick_us(1'b0),.dl_up(rst_n),.dl_active(rst_n),
        .link_up(rst_n),.outstanding(1'b0),.state(pcie_pkg::L0),.gen(3'd5),.transactions_pending,
        .csr_addr,.csr_be(4'h7),.csr_wdata,.csr_write,.csr_rdata,
        .req_valid,.req_ready,.req_error,.req_addr(64'd0),.req_op(pcie_tlp_pkg::CFG_RD),
        .req_target(16'h0200),.req_cookie(16'h5ace),.req_len(11'd1),.req_data(1024'd0),
        .req_first_be(4'hf),.req_last_be(4'b0),.rsp_valid,.rsp_ready(1'b1),
        .rsp_cookie,.rsp_status,.rsp_data,.rsp_len,
        .tx_valid,.tx_tlp,.tx_ready({1'b1,tx_ready,1'b1}),.rx_tlp_valid({rx_valid,2'b0}),.rx_ready,
        .rx_tlp({{(T-128){1'b0}},32'hfeed1234,h,{(2*T){1'b0}}}),
        .rx_dwords({h[6] ? 11'd4 : 11'd3,22'b0}),.rx_cpl_level(7'd0),.rx_cpl_prior(4'd0),
        .turn_off(1'b0),.aspm_reject(1'b0),.irq_valid(1'b0),.correctable(2'd0),
        .rejected_poison(2'b0),.fatal_error(2'd0),.old_post(1'b0),.errors);

    task automatic reply(input logic [7:0] kind, input logic [2:0] status,
                         input logic [9:0] tag, input bit other_id, fatal, unexpected=0);
        h=0;
        h[7:0]=kind;
        {h[15],h[11],h[87:80]}=tag;
        h[31:24]=h[6] ? 1 : 8'hff; // Length is ignored on Cpl.
        h[63:32]={8'd4,status,5'b0,16'h0002};
        h[64]=other_id;
        rx_valid=1; #1;
        if ({rx_ready[2],rp.unexpected_cpl,errors}!=={1'b1,unexpected,1'b0,fatal,2'b0})
            $fatal(1,"kind=%h status=%b tag=%h other_id=%b unexpected=%b errors=%b",
                   kind,status,tag,other_id,rp.unexpected_cpl,errors);
        @(negedge clk); rx_valid=0;
        if (csr_rdata[19:16]!=={1'b0,fatal,2'b0}) $fatal(1,"Device Status");
        if (fatal) begin
            csr_write=1; csr_wdata=32'h00042810;
            @(negedge clk); csr_write=0;
            if (csr_rdata[19:16]!==0) $fatal(1,"Fatal W1C");
        end
    endtask

    logic [95:0] request;
    int sent;
    always @(posedge clk) begin
        if (tx_ready && tx_valid[1]) sent++;
        if (rst_n && !tx_ready && rsp_valid) $fatal(1,"premature response");
    end
    initial begin
        repeat (2) @(negedge clk);
        rst_n=1; csr_addr=12'h018; csr_write=1; csr_wdata=32'h00020200;
        @(negedge clk); csr_write=0; csr_addr=12'h068;
        tx_ready=1; req_valid=1; #1;
        request=tx_tlp[T+:96];
        if ({req_ready,req_error,tx_valid[1],request[55:32]}!=={3'b101,24'b0}) $fatal(1,"issue");
        @(negedge clk); req_valid=0; tx_ready=0;
        reply(CPLD,SC,10'h100,0,0,1);
        reply(CPL,UR,0,1,0,1);
        reply(CPLD,CRS,0,0,1);
        reply(CPLD,UR,10'h100,0,1);
        reply(CPLD,CA,0,1,1);
        reply(8'h4b,3'b111,10'h200,0,1);
        if ({csr_rdata[21],transactions_pending,tx_valid[1]}!==3'b110) $fatal(1,"live Tag");

        reply(CPL,CRS,0,0,0);
        reply(CPLD,SC,0,0,0,1);
        reply(CPLD,CRS,0,0,1);
        reply(CPL,CA,0,0,0,1);
        reply(CPLD,3'b011,0,0,1);
        if ({csr_rdata[21],transactions_pending,tx_valid[1],tx_tlp[T+:96]}!=={3'b011,request})
            $fatal(1,"retry changed");
        csr_addr=12'h01c; #1;
        if (csr_rdata[29:28]!==0) $fatal(1,"stray abort");
        tx_ready=1; csr_addr=12'h068;
        @(negedge clk);
        if (!csr_rdata[21]) $fatal(1,"retry outstanding");
        reply(CPL,3'b111,0,0,0);
        if ({transactions_pending,rsp_valid,rsp_cookie,rsp_status,rsp_len,rsp_data[31:0]}!==
            {2'b01,16'h5ace,UR,11'd0,32'hffffffff}) $fatal(1,"reserved status");
        csr_addr=12'h01c;
        @(negedge clk);
        if (csr_rdata[29:28]!==2'b10 || sent!=2 || rsp_valid) $fatal(1,"retirement");
        $display("PASS RP CplD format, wide Tag, wrong ID, blocked CRS retry, reserved status");
        $finish;
    end
endmodule
