// Gen5 x16 W32. Fill the Completion queue faster than its one-packet
// read port. Change Device Control after the long CplD has arrived.
module tb_cpl_mps_queue #(parameter bit POISON=0, IDLE_BEAT=0);
    import pcie_tlp_pkg::*;
    import pcie_dl_pkg::*;
    localparam int T=256*8+160;
    bit clk, rst_n, req_valid, csr_write;
    bit [3:0] offset;
    bit [511:0] rx_data;
    bit [2559:0] short_frames;
    bit [11:0] csr_addr;
    bit [31:0] csr_wdata;
    wire [31:0] csr_rdata;
    wire [2:0] tx_valid, tx_ready, rx_tlp_valid, rx_ready, mps;
    wire [1:0] rejected_poison;
    wire [3*T-1:0] tx_tlp, rx_tlp;
    wire [32:0] tx_dwords, rx_dwords;
    wire [POST_CFG_W-1:0] posted_cfg, rx_posted_cfg;
    wire [41:0] io_cfg;
    wire [2:1] rx_oversize;
    wire [5:0] rx_cpl_level;
    wire [3:0] rx_cpl_prior, errors;
    wire dl_active, dl_up, outstanding, rx_np_upstream, old_post;
    wire bad_tlp, framing_error, overflow, malformed_tlp;
    wire req_ready, req_error, rsp_valid, rsp_last, rsp_poisoned, transactions_pending;
    wire [15:0] rsp_cookie;
    wire [2:0] rsp_status;
    wire [10:0] rsp_len;
    wire [2047:0] rsp_data;
    int issued, responses, faults, depth_on_push;
    bit popped;
    logic [63:0] header[0:13];
    always #5 clk=!clk;
    pcie_dl #(.ROOT_PORT(1),.LANES(16),.MAX_PAYLOAD(256),.POST_CFG_W(POST_CFG_W)) dl(
        .clk,.rst_n,.link_up(rst_n),.in_l0(rst_n),.tx_hold(1'b0),.capture_data(rst_n),
        .gen(3'd5),.mps,.link_width(5'd16),.pclk_rate(5'd4),.symbol_step(rst_n),.tx_take(rst_n),
        .pause_req(1'b0),.block_offset(offset),.rx_valid(rst_n),.block_start(offset==0),
        .os_boundary(1'b0),.rx_error(1'b0),.rx_data,.rx_k(64'b0),.link_disable(1'b0),
        .feature_enable(1'b0),.extended_sync(1'b0),.dl_up,.dl_active,.outstanding,
        .tx_valid,.tx_ready,.tx_tlp,.tx_dwords,.posted_cfg,.io_cfg,.rx_posted_cfg,.rx_np_upstream,.old_post,
        .rx_cpl_level,.rx_cpl_prior,.rejected_poison,.rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,.rx_oversize,
        .pm_valid(1'b0),.pm_type(8'd0),.block_tlp(1'b0),.ack_only(1'b0),.aspm_reject(1'b0),
        .bad_tlp,.framing_error,.overflow,.malformed_tlp);
    pcie_tl #(.ROOT_PORT(1),.LANES(16),.MAX_PAYLOAD(256),.TAGS(16),.CPL_DEPTH(32)) rp(
        .clk,.rst_n,.tick_us(1'b0),.cpl_tick_us(1'b0),.link_up(rst_n),.dl_up,.dl_active,
        .state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd16),.outstanding,.aspm_reject(1'b0),.mps,
        .tx_valid,.tx_ready,.tx_tlp,.tx_dwords,.posted_cfg,.io_cfg,.rx_posted_cfg,.rx_np_upstream,.old_post,
        .rx_cpl_level,.rx_cpl_prior,.rejected_poison,.rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,.rx_oversize,
        .csr_write,.csr_addr,.csr_wdata,.csr_rdata,.csr_be(4'hf),.irq_valid(1'b0),.turn_off(1'b0),
        .correctable(2'd0),.fatal_error(2'd0),.errors,.transactions_pending,
        .req_valid,.req_ready,.req_error,.req_op(pcie_tlp_pkg::MRD),.req_addr(64'h1000),
        .req_cookie(issued[15:0]),.req_len(issued<12 ? 11'd1 : 11'd64),
        .req_first_be(4'hf),.req_last_be(issued<12 ? 4'd0 : 4'hf),.rsp_ready(1'b1),
        .rsp_valid,.rsp_status,.rsp_cookie,.rsp_last,.rsp_poisoned,.rsp_data,.rsp_len);

    task automatic write_csr(input int addr, value);
        csr_write=1; csr_addr=addr; csr_wdata=value;
        @(negedge clk); csr_write=0;
    endtask
    function automatic logic [63:0] control(input logic [31:0] p);
        return {dllp_crc(p),p,SDP_TOKEN};
    endfunction
    function automatic logic [2207:0] frame(input int sn, words, bytes);
        logic [2207:0] f;
        logic [31:0] crc;
        f={completion_header(header[sn<13 ? sn : 13],16'h0100,SC,words,bytes,0),
           stp_token(words+5,sn)};
        f[32+22]=POISON && sn==12;
        for (int i=0;i<words;i++) f[128+32*i+:32]=sn;
        crc=seq_crc(sn);
        for (int i=4;i<(words+4)*4;i++) crc=crc_byte(crc,f[8*i+:8]);
        f[32*(words+4)+:32]=~crc;
        return f;
    endfunction
    task automatic send_long(input int sn, words, bytes);
        logic [2559:0] f;
        f=frame(sn,words,bytes);
        for (int i=0;i<words+5;i+=16) begin
            rx_data=f[32*i+:512]; @(negedge clk);
        end
        rx_data=0;
    endtask
    always @(posedge clk) if (rst_n) begin
        offset<=offset+4;
        if (bad_tlp || framing_error || overflow || malformed_tlp || req_error)
            $fatal(1,"bad=%b framing=%b overflow=%b malformed=%b request=%b",bad_tlp,framing_error,overflow,malformed_tlp,req_error);
        if (req_valid && req_ready) begin
            header[issued]<=tx_tlp[T+:64]; issued<=issued+1;
        end
        if (errors[2]) faults++;
        if (dl.store.pushes[2][0] && dl.packets[87:80]==header[12][55:48]) begin
            if (mps!==1 || depth_on_push) $fatal(1,"target enqueue");
            depth_on_push=rx_cpl_level;
        end
        if (rx_tlp_valid[2] && rx_ready[2] && rx_tlp[2*T+80+:8]==header[12][55:48]) begin
            if (mps!==0 || !depth_on_push || popped) $fatal(1,"target dequeue");
            popped=1;
        end
        if (rsp_valid) begin
            if (rsp_status!==SC || rsp_cookie!==(responses<13 ? responses : 13) ||
                rsp_poisoned!==(POISON && responses==12) ||
                rsp_len!==(responses<12 ? 1 : responses==12 ? 64 : 32) ||
                rsp_data[31:0]!==(responses<13 ? responses : responses+1) || rsp_last!==(responses!=13))
                $fatal(1,"response %0d cookie=%0d length=%0d",responses,rsp_cookie,rsp_len);
            responses++;
        end
    end
    initial begin
        repeat(3) @(negedge clk); rst_n=1; @(negedge clk);
        rx_data[0+:64]=control(fc_packet(FC1,POSTED,8,64,0,0));
        rx_data[128+:64]=control(fc_packet(FC1,NONPOSTED,32,32,0,0));
        rx_data[256+:64]=control(fc_packet(FC1,COMPLETION,0,0,0,0));
        rx_data[384+:64]=control(fc_packet(FC2,POSTED,8,64,0,0));
        @(negedge clk); rx_data=0; wait(dl_active); @(negedge clk);
        write_csr('h004,2); write_csr('h020,0); write_csr('h068,'h1020);
        if (POISON) write_csr('h03c,'h10000); // Bridge Control Parity Error Response
        req_valid=1; while (issued<14) @(negedge clk); req_valid=0;
        rx_data=control(ack_packet(0,13)); @(negedge clk);
        for (int i=0;i<12;i++) short_frames[192*i+:192]=frame(i,1,4);
        for (int i=0;i<5;i++) begin
            rx_data=short_frames[512*i+:512];
            @(negedge clk);
        end
        if (IDLE_BEAT) begin rx_data=0; @(negedge clk); end
        send_long(12,64,256); @(negedge clk);
        if (depth_on_push!=4-IDLE_BEAT || popped) $fatal(1,"queue depth %0d",depth_on_push);
        write_csr('h068,'h1000); repeat(8) @(negedge clk);
        if (!popped || responses!=13 || faults) $fatal(1,"after resize responses=%0d faults=%0d",responses,faults);
        csr_addr='h01c; #1;
        if ({csr_rdata[31],csr_rdata[24]}!=={2{POISON}})
            $fatal(1,"Secondary Status parity %h",csr_rdata[31:16]);
        send_long(13,64,256); repeat(4) @(negedge clk);
        if (responses!=13 || faults!=1 || !transactions_pending) $fatal(1,"oversize accepted");
        send_long(14,32,256); send_long(15,32,128); repeat(4) @(negedge clk);
        if (responses!=15 || faults!=1 || transactions_pending) $fatal(1,"tag retirement");
        $display("PASS Gen5 x16: 14 Tags, MPS 256 to 128, queued CplD EP=%b, oversized CplD and two legal fragments",POISON);
        $finish;
    end
    initial #5000 $fatal(1,"stalled");
endmodule
