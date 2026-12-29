// PCIe Base 5.0 5.3.3.2.1. A Posted write holds PM_PME and PME_TO_Ack
// behind it while the peer starts requesting L2/L3 Ready.
module tb_pm_fence #(parameter bit RESTART=1);
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit clk, rst_n, in_l0, turn_off, csr_write, release_write, got_eios;
    bit [3:0] offset;
    bit [11:0] csr_addr;
    bit [31:0] csr_wdata;
    bit [255:0] incoming;
    wire [255:0] tx_data;
    wire [31:0] csr_rdata;
    wire [2:0] rx_tlp_valid, rx_ready, tx_valid, tx_ready;
    wire [1:0] rejected_poison;
    wire [3*T-1:0] rx_tlp, tx_tlp;
    wire [32:0] rx_dwords, tx_dwords;
    wire [POST_CFG_W-1:0] posted_cfg, rx_posted_cfg;
    wire [41:0] io_cfg;
    wire [6:0] rx_cpl_level;
    wire [3:0] rx_cpl_prior;
    wire [3:0] errors;
    wire [7:0] pm_type;
    wire rx_np_upstream, old_post, dl_up, dl_active, outstanding, have_fc, block_tlp, pm_valid, ack_only;
    wire rx_pm_l1, rx_pm_l23, rx_pm_ack, rx_pm_aspm, aspm_reject, enter_sleep, enter_l2;
    wire turn_off_seen, turn_off_ack, root_irq, mem_p_valid, transactions_pending;
    int sent, replies, writes;
    bit acked;
    always #5 clk=!clk;
    always @(posedge clk) offset<=in_l0 ? offset+4 : 0;
    pcie_dl #(.ROOT_PORT(1),.LANES(8),.CPL_DEPTH(64),.POST_CFG_W(POST_CFG_W)) dl(
        .clk,.rst_n,.link_up(rst_n),.in_l0,.tx_hold(enter_sleep),.capture_data(in_l0),
        .gen(3'd5),.mps(3'd0),.link_width(5'd8),.pclk_rate(5'd4),.symbol_step(in_l0),
        .tx_take(in_l0),.pause_req(1'b0),.block_offset(offset),.tx_data,.rx_valid(in_l0),
        .block_start(offset==0),.os_boundary(1'b0),.rx_error(1'b0),
        .rx_data(dl_active ? incoming : tx_data),.rx_k(32'd0),.link_disable(1'b0),
        .feature_enable(1'b0),.extended_sync(1'b0),.dl_up,.dl_active,
        .tx_valid,.tx_tlp,.tx_dwords,.tx_ready,.rx_ready,.rx_tlp,.rejected_poison,.rx_tlp_valid,.rx_dwords,
        .posted_cfg,.io_cfg,.rx_posted_cfg,.rx_np_upstream,.old_post,.rx_cpl_prior,.rx_cpl_level,
        .pm_valid,.pm_type,.block_tlp,.ack_only,.aspm_reject,.rx_pm_l1,.rx_pm_l23,
        .rx_pm_ack,.rx_pm_aspm,.outstanding,.have_fc);
    pcie_pm #(.ROOT_PORT(1)) pm(
        .clk,.rst_n,.tick_us(1'b0),.dl_active,.in_l0,.d3hot(1'b0),.turn_off_seen,.turn_off_ack,
        .outstanding,.transactions_pending,.tl_pending(|tx_valid),.have_fc,
        .rx_pm_l1,.rx_pm_l23,.rx_pm_ack,.rx_pm_aspm,.got_eios,.idle_reached(1'b0),
        .pclk_rate(5'd4),.reply_ready(tx_ready[0]),.aspm_reject,.block_tlp,.pm_valid,.ack_only,
        .enter_sleep,.enter_l2,.pm_type);
    pcie_tl #(.ROOT_PORT(1),.LANES(8)) rp(
        .posted_cfg,.io_cfg,.rx_posted_cfg,.rx_np_upstream,.old_post,.rx_cpl_prior,.rx_cpl_level,
        .clk,.rst_n,.aspm_reject,.tick_us(1'b0),.cpl_tick_us(1'b0),.link_up(rst_n),.dl_active,.dl_up,.outstanding,
        .state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd8),.tx_precode(1'b0),.feature_valid(1'b0),
        .eq_status(12'hfff),.retimers(2'b0),.remote_features(23'd0),.lane_error(8'd0),
        .eq_event(3'd0),.enhanced_rx(2'd0),.bw_event(2'd0),.gen2_deemphasis(1'b0),
        .parity_error(8'd0),.first_parity_error(8'd0),.second_parity_error(8'd0),
        .trained_presets(120'd0),.margin_status(128'd0),.correctable(2'b0),.fatal_error(2'b0),
        .tx_valid,.tx_ready,.tx_tlp,.tx_dwords,.rejected_poison,.rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,
        .csr_write,.csr_addr,.csr_be(4'hf),.csr_wdata,.csr_rdata,.req_valid(1'b0),.req_op(3'd0),
        .req_addr(64'd0),.req_target(16'd0),.req_cookie(16'd0),.req_len(11'd1),
        .req_first_be(4'hf),.req_last_be(4'h0),.req_data(1024'd0),.rsp_ready(1'b1),
        .mem_p_valid,.mem_p_ready(release_write),.mem_np_ready(1'b1),.mem_rsp_valid(1'b0),
        .mem_abort(1'b0),.mem_rdata(1024'd0),.irq_valid(1'b0),.turn_off,.errors,.root_irq,
        .turn_off_ack,.turn_off_seen,.transactions_pending);
    function automatic logic [191:0] tlp(input logic [11:0] seq,input logic [127:0] packet);
        logic [31:0] crc;
        crc=seq_crc(seq);
        for (int i=0;i<16;i++) crc=crc_byte(crc,packet[i*8+:8]);
        return {~crc,packet,stp_token(6,seq)};
    endfunction
    function automatic logic [63:0] dllp(input logic [31:0] p);
        return {dllp_crc(p),p,SDP_TOKEN};
    endfunction
    task automatic beat(input logic [255:0] data);
        incoming=data;
        @(negedge clk); incoming=0;
    endtask
    always @(posedge clk) if (rst_n) begin
        if (dl.bad_dllp || dl.bad_tlp || dl.framing_error || dl.protocol_error || dl.overflow || |errors)
            $fatal(1,"link or transaction error");
        if (mem_p_valid && release_write) writes++;
        if (tx_data[3:0]==15) begin
            if (tx_data[191:0]!==tlp(0,message_header(0,3,8'h19))) $fatal(1,"unexpected TLP");
            sent++;
            $display("%0t PME_Turn_Off transmission %0d",$time,sent);
        end
        if (tx_data[63:0]==dllp(ack_packet(0,2))) acked=1;
        if (got_eios && !(pm_valid && enter_sleep && dl.ready)) $fatal(1,"missing Ack opportunity");
        if (tx_data[63:0]==dllp(PM_ACK)) begin
            if (enter_sleep) $fatal(1,"PM_Request_Ack after EIOS");
            if (!turn_off_ack || !root_irq || csr_rdata!==32'h10100 || writes!=1 || outstanding)
                $fatal(1,"premature PM_Request_Ack writes=%0d PME=%h TO_Ack=%b queued=%0d",
                       writes,csr_rdata,turn_off_ack,dl.store.posted_level);
            replies++;
        end
    end
    initial begin
        repeat(3) @(negedge clk); rst_n=1; in_l0=1;
        wait(dl_active); @(negedge clk);
        csr_write=1; csr_addr=4; csr_wdata=6; beat(0);
        csr_addr=12'h07c; csr_wdata=8; beat(0);
        csr_write=0; csr_addr=12'h080;
        beat(tlp(0,request_header(MWR,64'h40001000,0,16'h0100,0,0,1,15,0)));
        beat(tlp(1,message_header(16'h0100,0,8'h18)));
        turn_off=1; beat(0); turn_off=0;
        wait(sent==1); @(negedge clk);
        beat(dllp(ack_packet(1,12'hfff)));
        wait(sent==2); @(negedge clk);
        beat(dllp(ack_packet(0,0)));
        beat(tlp(2,message_header(16'h0100,5,8'h1b)));
        wait(acked); @(negedge clk);
        if (!mem_p_valid || outstanding || dl.store.posted_level!=3) $fatal(1,"queue setup");
        $display("%0t DL ACK 2 sent with write, PM_PME and PME_TO_Ack queued",$time);
        repeat(16) beat(dllp(PM_L23));
        if (!block_tlp || !enter_l2) $fatal(1,"missed request");
        if (RESTART) begin
            in_l0=0; repeat(5) beat(0);
            in_l0=1; release_write=1;
            repeat(8) beat(0);
            if (replies || !turn_off_ack || !root_irq || block_tlp) $fatal(1,"Recovery or retirement");
        end else begin
            repeat(3000) beat(dllp(PM_L23));
            if (!block_tlp || replies || root_irq || turn_off_ack) $fatal(1,"lost ordering");
            release_write=1;
        end
        repeat(12) beat(dllp(PM_L23));
        if (replies<8 || sent!=2) $fatal(1,"response sequence");
        got_eios=1; beat(0);
        got_eios=0;
        // Deliberately hold L0 past the EIOS edge to check the transmit hold.
        repeat(3) begin
            beat(0);
            if (!enter_sleep || !enter_l2 || pm_valid) $fatal(1,"L2/L3 Ready");
        end
        $display("PASS Gen5 x8 RP: replay, ordered PME/TO_Ack, restart=%b and %0d PM_Request_Ack DLLPs",RESTART,replies);
        $finish;
    end
    initial #40000 $fatal(1,"stalled");
endmodule
