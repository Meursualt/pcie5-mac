// RP requester limits are sampled at admission. Old reads retain their
// byte counts and Cookies even after the second read's Tag is reused.
module tb_req_window;
    import pcie_tlp_pkg::*;
    localparam int W=2048, T=W+160;
    bit clk, rst_n, csr_write, req_valid, rsp_ready;
    always #5 clk=!clk;
    bit [11:0] csr_addr;
    bit [3:0] csr_be;
    bit [31:0] csr_wdata;
    wire [31:0] csr_rdata;
    bit [2:0] req_op, tx_ready=7, rx_tlp_valid;
    bit [10:0] req_len;
    bit [15:0] req_cookie;
    wire [63:0] req_addr=64'h81000000+{req_cookie[1:0],12'b0};
    wire [W-1:0] req_data={64{32'h5a01cafe}};
    wire [2:0] tx_valid, rx_ready, rsp_status;
    wire [3*T-1:0] tx_tlp;
    wire [32:0] tx_dwords;
    bit [3*T-1:0] rx_tlp;
    bit [32:0] rx_dwords;
    wire req_ready, req_error, rsp_valid, rsp_last, rsp_poisoned, transactions_pending;
    wire [15:0] rsp_cookie;
    wire [10:0] rsp_len;
    wire [12:0] rsp_byte_count;
    wire [6:0] rsp_lower;
    wire [W-1:0] rsp_data;
    wire [3:0] errors;
    wire [POST_CFG_W-1:0] posted_cfg;
    pcie_tl #(.ROOT_PORT(1),.LANES(1),.MAX_PAYLOAD(256),.TAGS(2)) dut(
        .clk,.rst_n,.tick_us(1'b0),.cpl_tick_us(1'b0),.state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd1),
        .link_up(rst_n),.dl_up(rst_n),.dl_active(rst_n),.outstanding(1'b0),.aspm_reject(1'b0),
        .tx_precode(1'b0),.feature_valid(1'b0),.remote_features(23'd0),.eq_status(12'd0),.eq_event(3'd0),
        .enhanced_rx(2'd0),.bw_event(2'd0),.gen2_deemphasis(1'b0),.retimers(2'd0),.lane_error(1'b0),
        .parity_error(1'b0),.first_parity_error(1'b0),.second_parity_error(1'b0),
        .trained_presets(15'h444),.margin_status(16'h9c38),.correctable(2'd0),.rejected_poison(2'b0),.fatal_error(2'd0),
        .posted_cfg,.rx_posted_cfg(posted_cfg),.rx_np_upstream(1'b0),.old_post(1'b0),
        .rx_cpl_prior(4'd0),.rx_cpl_level(7'd0),.rx_oversize(2'b0),
        .tx_valid,.tx_ready,.tx_tlp,.tx_dwords,.rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,
        .csr_write,.csr_addr,.csr_be,.csr_wdata,.csr_rdata,.transactions_pending,.errors,
        .req_valid,.req_op,.req_addr,.req_target(16'd0),.req_cookie,.req_len,.req_data,
        .req_first_be(4'hf),.req_last_be(4'hf),.req_ready,.req_error,
        .rsp_valid,.rsp_ready,.rsp_cookie,.rsp_len,.rsp_byte_count,.rsp_lower,.rsp_status,.rsp_last,
        .rsp_poisoned,.rsp_data,.mem_p_ready(1'b1),.mem_np_ready(1'b1),.mem_rsp_valid(1'b0),
        .mem_abort(1'b0),.mem_rdata(2048'd0),.irq_valid(1'b0),.turn_off(1'b0));

    logic [63:0] request[3];
    int reads, writes, rejections;
    always @(posedge clk) if (rst_n) begin
        if (errors!==0 || tx_valid[2]) $fatal(1,"unexpected TL event");
        if (req_valid && req_ready && req_error) rejections++;
        if (tx_valid[1] && tx_ready[1]) begin
            if (tx_dwords[21:11]!==3 || tx_tlp[T+:8]!==0 || address_of(tx_tlp[T+:128])!==req_addr ||
                length_dw(tx_tlp[T+:32])!==req_len) $fatal(1,"MRd header");
            request[req_cookie[1:0]]=tx_tlp[T+:64];
            reads++;
        end
        if (tx_valid[0] && tx_ready[0]) begin
            if (tx_dwords[10:0]!==67 || tx_tlp[7:0]!==8'h40 || tx_tlp[96+:W]!==req_data ||
                address_of(tx_tlp[127:0])!==req_addr || length_dw(tx_tlp[31:0])!==req_len)
                $fatal(1,"MWr packet");
            writes++;
        end
    end
    task automatic offer(input bit wr, input int index);
        req_valid=1; req_op=wr ? MWR : MRD; req_cookie='hc000+index; req_len=index ? 64 : 1024;
    endtask
    task automatic decision(input logic [3:0] expected);
        #1;
        if ({req_ready,req_error,tx_valid[1:0]}!==expected)
            $fatal(1,"request %h got %b expected %b",req_cookie,{req_ready,req_error,tx_valid[1:0]},expected);
    endtask
    task automatic write_csr(input logic [11:0] off, input logic [3:0] be,
                             input logic [15:0] value, expected, input logic [3:0] same_edge=0);
        csr_addr=off; csr_be=be; csr_wdata=off=='h020 ? 'h8ff08000 : value; csr_write=1;
        if (req_valid) decision(same_edge);
        @(negedge clk); csr_write=0; #1;
        if (csr_rdata[15:0]!==expected) $fatal(1,"CSR %h got %h",off,csr_rdata);
    endtask
    // Queue the interleaved responses, then check them after the reused Tag retires.
    task automatic fragment(input bit drain, input int id, part);
        logic [12:0] bytes;
        logic [10:0] words;
        logic [W-1:0] payload;
        bytes=(id ? 256 : 4096)-128*part;
        words=id==2 ? 64 : 32;
        payload={64{16'(id),16'(part)}};
        if (words==32) payload[W-1:1024]=0;
        if (!drain) begin
            rx_tlp[2*T+:T]={64'd0,payload,completion_header(request[id],16'h100,SC,words,bytes,0)};
            rx_dwords[32:22]=words+3; rx_tlp_valid=4;
            @(posedge clk); if (!rx_ready[2]) $fatal(1,"Completion blocked");
            @(negedge clk); rx_tlp_valid=0;
        end else begin
            rsp_ready=1;
            @(posedge clk);
            if (rsp_valid!==1 || rsp_cookie!=='hc000+id || rsp_len!==words || rsp_byte_count!==bytes ||
                rsp_lower!==0 || rsp_status!==SC || rsp_poisoned!==0 || rsp_last!==(bytes==4*words) ||
                rsp_data!==payload) $fatal(1,"response %0d/%0d",id,part);
            @(negedge clk);
        end
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        write_csr('h020,15,0,'h8000); write_csr(4,1,2,2);
        write_csr('h068,1,'h0020,'h2820); write_csr('h068,2,'h5000,'h5020);
        for (int i=0;i<2;i++) begin
            offer(0,i); decision(4'b1010); @(negedge clk);
        end
        if (request[0][55:48]===request[1][55:48]) $fatal(1,"aliased Tags");
        offer(0,2); // Blocked by Tags. Lower only MRRS, then reject.
        write_csr('h068,2,0,'h0020,0);
        decision(4'b1100); @(negedge clk);
        offer(1,3); tx_ready[0]=0; // The 256-byte posted write is still legal.
        write_csr('h068,1,'h5000,0,4'b0001);
        decision(4'b1100); @(negedge clk); req_valid=0; tx_ready[0]=1;
        fragment(0,0,0); fragment(0,1,0);
        write_csr('h068,1,'h5020,'h0020);
        offer(1,3); decision(4'b1001); @(negedge clk); req_valid=0;
        write_csr('h068,2,'h5000,'h5020);
        offer(0,2); decision(0); // Both original Tags are still live.
        fragment(0,0,1); fragment(0,1,1);
        // On this edge the read is accepted at the old MRRS.
        write_csr('h068,2,0,'h0020,4'b1010); req_valid=0;
        if (request[2][55:48]!==request[1][55:48]) $fatal(1,"wrong Tag reuse");
        fragment(0,2,0);
        for (int i=2;i<32;i++) fragment(0,0,i);
        if (transactions_pending || reads!=3 || writes!=1 || rejections!=2) $fatal(1,"request counts");
        fragment(1,0,0); fragment(1,1,0); fragment(1,0,1); fragment(1,1,1); fragment(1,2,0);
        for (int i=2;i<32;i++) fragment(1,0,i);
        if (rsp_valid) $fatal(1,"extra response");
        // Accept a Posted write on the lowering edge. A second identical
        // request on the next edge is already above the new MPS.
        offer(1,3);
        write_csr('h068,1,0,0,4'b1001);
        decision(4'b1100); @(negedge clk); req_valid=0;
        if (writes!=2 || rejections!=3 || transactions_pending) $fatal(1,"MWr admission edge");
        $display("PASS RP MPS/MRRS: 4 KiB, 2 Tags, 3 rejects, 35 interleaved Completions");
        $finish;
    end
endmodule
