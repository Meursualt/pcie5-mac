// A 4 KiB-capable transmitter feeds a 128 B receiver. The data link
// must decide integrity before the transaction layer enforces its MPS.
module tb_rx_limits;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int T=1184, BIG=8*(4096+20);
    bit clk, rst_n, legacy, external_tx, launch, csr_write;
    bit [3:0] offset;
    bit [BIG-1:0] packet;
    bit [10:0] words;
    bit [11:0] number;
    bit [31:0] crc;
    bit [11:0] csr_addr;
    wire [31:0] rx_data, tx_data, csr_rdata;
    wire [3:0] rx_k, tx_k, errors;
    wire [2:0] rx_tlp_valid, rx_ready, tx_valid;
    wire [1:0] rejected_poison;
    wire [3*T-1:0] rx_tlp, tx_tlp;
    wire [32:0] rx_dwords;
    wire dl_up, dl_active, ready, sent_tlp, bad_tlp, recovery_req, mem_p_valid, mem_np_valid, malformed_tlp;
    wire [1023:0] mem_p_data;
    wire [10:0] mem_p_len;
    bit read_rsp;
    int accepted, naks, bad, malformed, writes, reads, unexpected;
    always #5 clk=!clk;
    always @(posedge clk) offset<=rst_n ? offset+4 : 0;

    pcie_tx_framer #(.LANES(1),.MAX_PAYLOAD(4096)) peer(
        .clk,.rst_n,.link_up(rst_n),.legacy,.link_width(5'd1),.valid(launch),.is_dllp(1'b0),
        .packet,.dllp(32'd0),.dwords(words),.seq(number),.lcrc(crc),.ready,.sent_tlp,.step(rst_n),
        .pause_req(1'b0),.block_offset(offset),.data(rx_data),.data_k(rx_k));

    // Loop local InitFC back during initialization, then take packets from peer.
    wire [pcie_tlp_pkg::POST_CFG_W-1:0] posted_cfg, rx_posted_cfg;
    wire [41:0] io_cfg;
    wire rx_np_upstream, old_post;
    wire [5:0] rx_cpl_level;
    wire [3:0] rx_cpl_prior;
    pcie_dl #(.POST_CFG_W(pcie_tlp_pkg::POST_CFG_W),.ROOT_PORT(1),.LANES(1)) dl(
        .posted_cfg,.io_cfg,.rx_posted_cfg,.rx_np_upstream,.old_post,.rx_cpl_prior,.rx_cpl_level,
        .clk,.rst_n,.link_up(rst_n),.in_l0(rst_n),.tx_hold(1'b0),.capture_data(rst_n),
        .gen(legacy ? 3'd1 : 3'd5),.mps(3'd0),.link_width(5'd1),
        .pclk_rate(legacy ? 5'd0 : 5'd4),.symbol_step(rst_n),.tx_take(rst_n),
        .pause_req(1'b0),.block_offset(offset),.tx_data,.tx_k,.rx_valid(rst_n),
        .block_start(offset==0),.os_boundary(1'b0),.rx_error(1'b0),
        .rx_data(external_tx ? rx_data : tx_data),.rx_k(external_tx ? rx_k : tx_k),
        .link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),.dl_up,.dl_active,
        .tx_valid(3'b0),.tx_tlp({3*T{1'b0}}),.tx_dwords(33'd0),
        .rejected_poison,.rx_tlp_valid,.rx_tlp,.rx_dwords,.rx_ready,.aspm_reject(1'b0),.pm_valid(1'b0),.pm_type(8'd0),
        .block_tlp(1'b0),.ack_only(1'b0),.recovery_req,.bad_tlp,.malformed_tlp);
    pcie_tl #(.ROOT_PORT(1),.LANES(1)) tl(
        .posted_cfg,.io_cfg,.rx_posted_cfg,.rx_np_upstream,.old_post,.rx_cpl_prior,.rx_cpl_level({1'b0,rx_cpl_level}),
        .clk,.rst_n,.aspm_reject(1'b0),.tick_us(1'b0),.cpl_tick_us(1'b0),.link_up(rst_n),.dl_active,.dl_up,.outstanding(1'b0),
        .state(pcie_pkg::L0),.gen(legacy ? 3'd1 : 3'd5),.link_width(5'd1),
        .tx_precode(1'b0),.feature_valid(1'b0),.eq_status(12'hfff),.retimers(2'b0),
        .remote_features(23'd0),.lane_error(1'b0),.eq_event(3'd0),.enhanced_rx(2'd0),.bw_event(2'd0),
        .gen2_deemphasis(1'b0),.parity_error(1'b0),.first_parity_error(1'b0),
        .second_parity_error(1'b0),.trained_presets(15'h0444),.margin_status(16'h9c38),
        .correctable({bad_tlp,1'b0}),.fatal_error({malformed_tlp,1'b0}),.tx_ready(3'b111),.tx_valid,.tx_tlp,.rejected_poison,.rx_tlp_valid,.rx_ready,
        .rx_tlp,.rx_dwords,.csr_write,.csr_addr,.csr_be(4'hf),.csr_wdata(32'd6),.csr_rdata,
        .req_valid(1'b0),.req_op(3'b0),.req_addr(64'd0),.req_target(16'd0),.req_cookie(16'd0),
        .req_len(11'd1),.req_first_be(4'hf),.req_last_be(4'h0),.req_data(1024'd0),
        .rsp_ready(1'b1),.mem_p_ready(1'b1),.mem_p_valid,.mem_p_data,.mem_p_len,
        .mem_np_ready(1'b1),.mem_np_valid,
        .mem_rsp_valid(read_rsp),.mem_rdata(1024'h55aa00ff),.mem_abort(1'b0),.irq_valid(1'b0),
        .turn_off(1'b0),.errors);

    always @(posedge clk) read_rsp<=rst_n && mem_np_valid;
    always @(posedge clk) if (rst_n && external_tx) begin
        if (recovery_req || dl.overflow || dl.bad_dllp || dl.protocol_error || dl.fc_error)
            $fatal(1,"recovery/overflow/dllp/protocol/fc %b",{recovery_req,dl.overflow,dl.bad_dllp,dl.protocol_error,dl.fc_error});
        if (bad_tlp) bad++;
        if (dl.ack_grant && dl.ack_dllp[7:0]==NAK) naks++;
        if (|dl.accept) begin
            if (dl.sizes!==words || (words<=T/32 && dl.packets[31:0]!==packet[31:0]) ||
                dl.numbers!==accepted) $fatal(1,"length, header or sequence changed");
            accepted++;
        end
        if (errors[2]) malformed++;
        if (|errors[3] || errors[1] || errors[0]!==bad_tlp) $fatal(1,"wrong error type %b",errors);
        if (tl.unexpected_cpl) unexpected++;
        if (tx_valid[2]) begin
            if (tx_tlp[2*T+:8]!==CPLD || tx_tlp[2*T+11+:5]!==packet[15:11] ||
                tx_tlp[2*T+53+:3]!==SC || tx_tlp[2*T+96+:32]!==32'h55aa00ff)
                $fatal(1,"TC, Tag or payload changed %h",tx_tlp[2*T+:128]);
            reads++;
        end
        if (mem_p_valid) begin
            if (mem_p_len!=32 || mem_p_data!=={32{32'h55aa00ff}})
                $fatal(1,"invalid payload escaped validation");
            writes++;
        end
    end
    task automatic transmit(input logic [7:0] fmt, input int declared, actual,
                            input bit flip, input bit digest=0, input logic [2:0] tc=0);
        packet=0;
        packet[7:0]=fmt; packet[23]=digest; packet[14:12]=tc;
        packet[17:16]=declared[9:8]; packet[31:24]=declared[7:0];
        packet[63:56]=fmt==8'h30 ? 8'h18 : declared==1 ? 8'h0f : 8'hff;
        if (fmt==8'h00) {packet[15],packet[11]}=2'b11;
        for (int i=0;i<actual;i++) packet[96+32*i+:32]=32'h55aa00ff;
        words=3+actual;
        number=accepted;
        crc=seq_crc(number);
        for (int i=0;i<4*words;i++) crc=crc_byte(crc,packet[8*i+:8]);
        crc=(~crc)^flip;
        launch=1;
        do @(posedge clk); while(!ready);
        @(negedge clk); launch=0;
        wait(sent_tlp);
        if (fmt==8'h00) begin
            do @(posedge clk); while (!tx_valid[2]);
            @(negedge clk);
        end else repeat(7) @(negedge clk);
    endtask
    initial begin
        for (int g=0;g<2;g++) begin
            legacy=g==0; rst_n=0; external_tx=0;
            accepted=0; naks=0; bad=0; malformed=0; writes=0; reads=0; unexpected=0;
            repeat(3) @(negedge clk); rst_n=1;
            do @(negedge clk); while (!dl_active || !dl.ready); external_tx=1;
            csr_addr=4; csr_write=1; @(negedge clk); csr_write=0;
            csr_addr=12'h084; #1;
            if (!csr_rdata[20] || csr_rdata[21]) $fatal(1,"prefix capability");
            transmit(8'h40,64,64,1);
            if (bad!=1 || naks!=1 || accepted || malformed) $fatal(1,"LCRC precedence");
            transmit(8'h40,64,64,0);
            transmit(8'h4a,1024,1024,0);
            transmit(8'h40,33,33,0);
            transmit(8'h40,32,31,0);
            transmit(8'h90,0,1,0);
            transmit(8'h03,1,0,0);
            transmit(8'h0c,1,0,0);
            transmit(8'h5b,1,1,0);
            transmit(8'h2a,0,1,0);
            if (dl.flow.local_h[0]!=10 || dl.flow.local_h[1]!=8)
                $fatal(1,"credits returned for ambiguous or oversized TLP");
            // No VC Capability: all memory requests share VC0. Only
            // packet types explicitly requiring TC0 reject another TC.
            for (int tc=1;tc<=7;tc++) begin
                transmit(8'h40,32,32,0,0,tc);
                transmit(8'h00,1,0,0,0,tc);
                if (writes!=tc || reads!=tc || malformed!=9) $fatal(1,"TC%0d delivery",tc);
            end
            transmit(8'h4a,1,1,0,0,3); // no outstanding tag
            transmit(8'h30,0,1,0,0,7); // PM_PME
            transmit(8'h02,1,0,0,0,2); // I/O
            transmit(8'h04,1,0,0,0,4); // CfgRd0
            if (malformed!=12 || unexpected!=1 || dl.flow.local_h[0]!=18 || dl.flow.local_h[1]!=17)
                $fatal(1,"TC rules or credit return: malformed=%0d unexpected=%0d P=%0d NP=%0d",
                       malformed,unexpected,dl.flow.local_h[0],dl.flow.local_h[1]);
            transmit(8'h4a,34,34,0);
            transmit(8'h40,32,32,0,1);
            transmit(8'h40,32,33,0,1);
            transmit(8'h40,32,32,0);
            if (accepted!=31 || naks!=1 || bad!=1 || malformed!=14 || writes!=9)
                $fatal(1,"legacy=%b accepted=%0d naks=%0d bad=%0d malformed=%0d writes=%0d",
                       legacy,accepted,naks,bad,malformed,writes);
            csr_addr=12'h068; #1;
            if (csr_rdata[19:16]!==5) $fatal(1,"device status %h",csr_rdata);
        end
        $display("PASS Gen1/Gen5 RX limits, 4 KiB CplD, CRC, prefixes, TC preservation and restrictions, MPS and valid writes");
        $finish;
    end
    initial #50000 $fatal(1,"receive limit timeout");
endmodule
