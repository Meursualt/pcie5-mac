// Base 5.0 3.2.1 and 3.6.2.2. Before the first TLP only FFF is in
// the Ack/Nak window. Recovery preserves the window, LinkDown resets it.
module tb_ack_init #(parameter bit ROOT=0);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    bit clk, rst_n, link_up, in_l0, link_disable, send, expect_frame;
    bit inactive, expect_bad, feature_enable;
    bit [127:0] body;
    bit [255:0] rx_data;
    bit [31:0] rx_k;
    wire [255:0] tx_data;
    wire [31:0] tx_k;
    wire [2:0] tx_ready;
    wire dl_up, dl_active, received_dllp, protocol_error, outstanding;
    wire bad_dllp, framing_error, recovery_req, replay_timeout, fc_error;
    always #8 clk=!clk;
    pcie_dl #(.LANES(8),.ROOT_PORT(ROOT)) dut(
        .clk,.rst_n,.link_up,.in_l0,.tx_hold('0),.capture_data(link_up),
        .gen(3'd1),.mps(3'd0),.link_width(5'd8),.pclk_rate(5'd0),
        .symbol_step(link_up),.tx_take(in_l0),.pause_req('0),.block_offset(4'd0),
        .tx_data,.tx_k,.rx_valid(link_up),.block_start('0),.os_boundary('0),.rx_error('0),
        .rx_data,.rx_k,.link_disable,.feature_enable,.extended_sync('0),
        .dl_up,.dl_active,.received_dllp,.tx_valid({2'b0,send}),.tx_ready,
        .tx_tlp(3552'(body)),.tx_dwords(33'd4),.rx_ready(3'd7),.posted_cfg('0),.io_cfg(42'd0),
        .pm_valid('0),.pm_type(8'd0),.block_tlp('0),.ack_only('0),.aspm_reject('0),
        .outstanding,.bad_dllp,.framing_error,.protocol_error,.recovery_req,.replay_timeout,.fc_error);

    always @(posedge clk) if (rst_n) begin
        if (bad_dllp!==expect_bad || framing_error || recovery_req || replay_timeout || fc_error)
            $fatal(1,"unexpected link error");
        if (tx_k[0] && tx_data[7:0]==STP && !expect_frame) $fatal(1,"unexpected replay");
        if (inactive && |tx_k) $fatal(1,"transmission in DL_Inactive");
    end

    task automatic put(input bit [31:0] p, input bit fault=0);
        rx_data={192'd0,END_K,dllp_crc(p),p,SDP}; rx_k=32'h81;
        @(negedge clk); rx_data=0; rx_k=0;
        if (received_dllp!==(!inactive) || protocol_error) $fatal(1,"DLLP decode %h",p);
        @(negedge clk);
        if (protocol_error!==fault)
            $fatal(1,"DLLP %h DLPE=%b expected %b up=%b active=%b",p,protocol_error,fault,dl_up,dl_active);
    endtask

    task automatic empty_window(input bit up, active);
        put(ack_packet(0,12'hfff));
        put(ack_packet(1,12'hfff));
        put(ack_packet(0,0),!inactive);
        put(ack_packet(1,0),!inactive);
        if ({dl_up,dl_active,outstanding}!=={up,active,1'b0}) $fatal(1,"empty window changed");
    endtask

    task automatic initialize(input bit feature);
        feature_enable=feature;
        link_up=1; in_l0=1; link_disable=1; inactive=1;
        if (feature) repeat(15001) @(negedge clk);
        empty_window(0,0);
        // These two DLLPs end on the edge that leaves DL_Inactive.
        // One has an invalid sequence, the other a bad CRC.
        rx_data={128'd0,END_K,~dllp_crc(0),32'd0,SDP,END_K,dllp_crc(0),32'd0,SDP};
        rx_k=32'h8181;
        link_disable=0; @(negedge clk);
        inactive=0;
        if (received_dllp || bad_dllp) $fatal(1,"accepted DLLP on Inactive exit");
        if (tx_data[15:8]!==(feature ? FEATURE : 8'h40)) $fatal(1,"wrong first DLLP");
        // The next beat is eligible. A corrupt Ack reports only Bad DLLP.
        rx_data={192'd0,END_K,~dllp_crc(0),32'd0,SDP}; rx_k=32'h81;
        @(negedge clk); rx_data=0; rx_k=0; expect_bad=1;
        if (received_dllp || protocol_error) $fatal(1,"corrupt Ack accepted");
        @(negedge clk); expect_bad=0;
        if (protocol_error) $fatal(1,"corrupt Ack changed the retry window");
        if (feature) begin
            link_disable=1;
            empty_window(0,0);
            link_disable=0;
        end
        put(fc_packet(FC1,POSTED,8,64,0,0));
        if (feature && tx_data[15:8]!==8'h40) $fatal(1,"missing InitFC1-P");
        empty_window(0,0);
        put(fc_packet(FC1,NONPOSTED,8,8,0,0));
        put(fc_packet(FC1,COMPLETION,0,0,0,0));
        if (tx_data[15:8]!==8'hc0) $fatal(1,"missing InitFC2-P");
        empty_window(1,0);
        put(fc_packet(FC2,POSTED,8,64,0,0));
        put(fc_packet(FC2,NONPOSTED,8,8,0,0));
        put(fc_packet(FC2,COMPLETION,0,0,0,0));
        empty_window(1,1);
    endtask

    task automatic check_write(input bit fresh, input bit [11:0] id);
        bit [31:0] crc;
        crc=seq_crc(id);
        for (int i=0;i<16;i++) crc=crc_byte(crc,body[8*i+:8]);
        send=fresh; expect_frame=1;
        do @(posedge clk); while (!(tx_k[0] && tx_data[7:0]==STP));
        if (tx_ready[0]!==fresh || tx_k!==32'h00800001 ||
            tx_data!=={64'd0,END_K,~crc,body,id[7:0],4'd0,id[11:8],STP})
            $fatal(1,"wrong write seq=%h fresh=%b",id,fresh);
        @(negedge clk); send=0; expect_frame=0;
        if (!outstanding) $fatal(1,"missing retry entry");
    endtask

    initial begin
        body=pcie_tlp_pkg::request_header(pcie_tlp_pkg::MWR,64'h1000,0,16'h100,0,0,1,15,0);
        body[127:96]=32'h04030201;
        repeat(3) @(negedge clk); rst_n=1;
        initialize(1);
        check_write(1,0);
        // Good DLLPs can still arrive before the first Recovery TS.
        in_l0=0;
        put(ack_packet(1,12'hfff));
        if (!dl_active || !outstanding) $fatal(1,"Recovery lost write");
        in_l0=1; check_write(0,0);
        put(ack_packet(0,0));
        if (outstanding) $fatal(1,"Ack did not retire replay");
        check_write(1,1);
        in_l0=0; link_up=0;
        repeat(3) @(negedge clk);
        if (dl_up || outstanding) $fatal(1,"retry survived LinkDown");
        initialize(0);
        body[127:96]=32'hdeadbeef;
        check_write(1,0);
        put(ack_packet(0,0));
        if (outstanding) $fatal(1,"new link Ack");
        $display("PASS Gen1 x8 Ack/Nak window across initialization, Recovery and LinkDown ROOT=%b",ROOT);
        $finish;
    end
    initial #250000 $fatal(1,"stalled Ack initialization");
endmodule
