// Base 5.0 sections 5.2 and 5.4.1.2.1. Interrupt an ASPM rejection
// before and after the DL hands the NAK to the wire.
module tb_aspm_restart;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit clk, rst_n, in_l0, csr_write, req_valid, restarted;
    wire req_ready, req_error;
    bit [3:0] offset;
    bit [11:0] csr_addr;
    bit [31:0] csr_wdata;
    bit [255:0] incoming;
    wire [255:0] tx_data;
    wire [2:0] rx_tlp_valid, rx_ready, tx_valid, tx_ready;
    wire [1:0] rejected_poison;
    wire [3*T-1:0] rx_tlp, tx_tlp;
    wire [32:0] rx_dwords, tx_dwords;
    wire [POST_CFG_W-1:0] posted_cfg, rx_posted_cfg;
    wire [41:0] io_cfg;
    wire [6:0] rx_cpl_level;
    wire [1:0] rx_cpl_prior;
    wire [3:0] errors;
    wire [7:0] pm_type;
    wire rx_np_upstream, old_post, dl_up, dl_active, outstanding, have_fc, block_tlp, pm_valid, ack_only;
    wire rx_pm_l1, rx_pm_l23, rx_pm_ack, rx_pm_aspm, aspm_reject, enter_sleep, enter_l2;
    wire turn_off_seen, turn_off_ack, transactions_pending;
    int sent, writes;
    localparam logic [127:0] NAK_MSG=128'h00000000_00000000_14000000_00000034;
    always #5 clk=!clk;
    always @(posedge clk) offset<=in_l0 ? offset+4 : 0;
    pcie_dl #(.ROOT_PORT(1),.LANES(8),.RX_DEPTH(2),.CPL_DEPTH(64),.POST_CFG_W(POST_CFG_W)) dl(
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
        .rx_pm_l1,.rx_pm_l23,.rx_pm_ack,.rx_pm_aspm,.got_eios(1'b0),.idle_reached(1'b0),
        .pclk_rate(5'd4),.reply_ready(tx_ready[0]),.aspm_reject,.block_tlp,.pm_valid,.ack_only,
        .enter_sleep,.enter_l2,.pm_type);
    pcie_tl #(.RX_DEPTH(2),.ROOT_PORT(1),.LANES(8)) rp(
        .posted_cfg,.io_cfg,.rx_posted_cfg,.rx_np_upstream,.old_post,.rx_cpl_prior,.rx_cpl_level,
        .clk,.rst_n,.aspm_reject,.tick_us(1'b0),.cpl_tick_us(1'b0),.link_up(rst_n),.dl_active,.dl_up,.outstanding,
        .state(in_l0 ? pcie_pkg::L0 : pcie_pkg::RC_LOCK),.gen(3'd5),.link_width(5'd8),.tx_precode(1'b0),.feature_valid(1'b0),
        .eq_status(12'hfff),.retimers(2'b0),.remote_features(23'd0),.lane_error(8'd0),
        .eq_event(3'd0),.enhanced_rx(2'd0),.bw_event(2'd0),.gen2_deemphasis(1'b0),
        .parity_error(8'd0),.first_parity_error(8'd0),.second_parity_error(8'd0),
        .trained_presets(120'd0),.margin_status(128'd0),.correctable(2'b0),.fatal_error(2'b0),
        .tx_valid,.tx_ready,.tx_tlp,.tx_dwords,.rejected_poison,.rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,
        .csr_write,.csr_addr,.csr_be(4'hf),.csr_wdata,.req_valid,.req_ready,.req_error,.req_op(pcie_tlp_pkg::MWR),
        .req_addr(64'h40000000),.req_target(16'd0),.req_cookie(16'd0),.req_len(11'd1),
        .req_first_be(4'hf),.req_last_be(4'h0),.req_data({992'b0,writes}),.rsp_ready(1'b1),
        .mem_p_ready(1'b1),.mem_np_ready(1'b1),.mem_rsp_valid(1'b0),
        .mem_abort(1'b0),.mem_rdata(1024'd0),.irq_valid(1'b0),.turn_off(1'b0),.errors,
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

    always @(posedge clk) if (in_l0 && dl_active) begin
        if (dl.bad_dllp || dl.framing_error || dl.protocol_error || |errors || req_error || pm_valid)
            $fatal(1,"unexpected error or PM entry");
        if (tx_data[3:0]==15) begin
            case (sent)
                0,1,4: if (!req_ready || tx_data[191:0]!==tlp(12'(sent==4 ? 3 : sent),
                                  {writes,96'h00000040_0f000000_01000040})) $fatal(1,"write order");
                2,3: begin
                    if (!restarted) $fatal(1,"new NAK before restarted PM_Active_State_Request_L1");
                    if (req_ready || dl.replaying!=(sent==3) || tx_data[191:0]!==tlp(2,NAK_MSG))
                        $fatal(1,"NAK priority or replay");
                end
                default: $fatal(1,"extra TLP");
            endcase
            sent++;
        end
        if (req_valid && req_ready) writes<=writes+1;
    end
    task automatic recovery;
        in_l0=0;
        repeat(5) beat(0);
        if (!dl_active) $fatal(1,"lost DL state");
        in_l0=1;
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1; in_l0=1;
        wait(dl_active); @(negedge clk);
        csr_write=1; csr_addr=4; csr_wdata=6; beat(0);
        csr_addr=12'h020; csr_wdata=32'h40004000; beat(0);
        csr_write=0; req_valid=1;
        while (writes<2) beat(0);
        req_valid=0;
        beat(dllp(ack_packet(0,1)));
        repeat(3) beat(dllp(PM_ASPM));
        if (!aspm_reject || dl.credit_ok[0] || outstanding) $fatal(1,"NAK must be waiting for PH");
        recovery();
        beat(dllp(fc_packet(UPDATE,POSTED,3,17,0,0)));
        repeat(4) beat(0);
        if (sent!=2 || !dl.credit_ok[0]) $fatal(1,"waiting for request");
        beat(dllp(PM_ASPM));
        restarted=1; req_valid=1;
        // Begin Recovery immediately after DL accepts the new NAK.
        while (sent<3) beat(dllp(PM_ASPM));
        if (!outstanding || writes!=2) $fatal(1,"restarted request");
        recovery();
        beat(dllp(ack_packet(1,1)));
        repeat(5) beat(dllp(PM_ASPM));
        if (sent!=4 || !outstanding) $fatal(1,"missing DL retry");
        beat(dllp(ack_packet(0,2)));
        beat(dllp(fc_packet(UPDATE,POSTED,5,18,0,0)));
        while (writes<3) beat(0);
        req_valid=0;
        beat(dllp(ack_packet(0,3)));
        repeat(5) beat(0);
        if (sent!=5 || outstanding || aspm_reject) $fatal(1,"retirement");
        $display("PASS Gen5 x8 RP: wait for restarted ASPM request, NAK before write, replay NAK at seq 2");
        $finish;
    end
    initial #3000 $fatal(1,"timeout");
endmodule
