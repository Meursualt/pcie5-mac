// A corrupt replay followed by a duplicate must schedule both responses.
module tb_nak_duplicate;
    import pcie_dl_pkg::*;
    bit clk, rst_n, hold, send;
    bit [3:0] offset;
    bit [511:0] rx_data;
    wire [511:0] tx_data;
    wire [2:0] rx_tlp_valid, tx_ready;
    localparam logic [127:0] LOCAL_WRITE=128'h12345678_00100000_0f001000_01000040;
    int responses, writes, errors, duplicates, sent;
    wire dl_active, bad_tlp, framing_error;
    always #5 clk=!clk;
    pcie_dl #(.LANES(16),.RETRY_DEPTH(4)) dut(
        .clk,.rst_n,.link_up(rst_n),.in_l0(rst_n),.tx_hold(hold),.capture_data(rst_n),
        .gen(3'd5),.mps(3'd0),.link_width(5'd16),.pclk_rate(5'd4),
        .symbol_step(rst_n),.tx_take(rst_n),.pause_req(1'b0),.block_offset(offset),
        .rx_valid(rst_n),.block_start(offset==0),.os_boundary(1'b0),.rx_error(1'b0),
        .rx_data,.rx_k(64'b0),.link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),
        .dl_active,.tx_valid({2'd0,send && sent<4}),.tx_tlp(3552'(LOCAL_WRITE)),.tx_dwords(33'd4),.tx_data,.tx_ready,
        .rx_tlp_valid,.rx_ready(3'd7),.pm_valid(1'b0),.pm_type(8'd0),
        .block_tlp(1'b0),.ack_only(1'b0),.aspm_reject(1'b0),.bad_tlp,.framing_error);

    function automatic logic [63:0] control(input logic [31:0] p);
        return {dllp_crc(p),p,SDP_TOKEN};
    endfunction
    function automatic logic [191:0] wr(input int n, input bit damage=0);
        logic [127:0] body;
        logic [31:0] crc;
        body={n,96'h00000000_0f000002_01000040};
        crc=seq_crc(n[11:0]);
        for (int i=0;i<16;i++) crc=crc_byte(crc,body[8*i+:8]);
        return {~crc ^ 32'(damage),body,stp_token(6,n[11:0])};
    endfunction
    always @(posedge clk) if (rst_n) begin
        offset<=offset+4;
        if (framing_error) $fatal(1,"framing error");
        if (bad_tlp) errors++;
        if (rx_tlp_valid[0]) writes++;
        if (dut.duplicate) duplicates++;
        if (tx_ready[0]) sent<=sent+1;
        if (tx_data[15:0]==SDP_TOKEN && (tx_data[23:16]==ACK || tx_data[23:16]==NAK)) begin
            if (tx_data[63:0]!==control(responses==1 ? 32'h01000010 : 32'h01000000))
                $fatal(1,"response %0d = %h",responses,tx_data[47:16]);
            responses++;
        end
    end
    initial begin
        repeat(3) @(negedge clk); rst_n=1; @(negedge clk);
        rx_data[0+:64]=control(fc_packet(FC1,POSTED,8,64,0,0));
        rx_data[128+:64]=control(fc_packet(FC1,NONPOSTED,8,8,0,0));
        rx_data[256+:64]=control(fc_packet(FC1,COMPLETION,0,0,0,0));
        rx_data[384+:64]=control(fc_packet(FC2,POSTED,8,64,0,0));
        @(negedge clk); rx_data=0;
        wait(dl_active); @(negedge clk);
        rx_data={wr(1),64'd0,wr(0)};
        @(negedge clk); rx_data=0; repeat(6) @(negedge clk);
        if (responses!=1 || writes!=2 || errors) $fatal(1,"initial delivery");
        // Peer lost ACK 1. Replay 0 is corrupt, replay 1 is intact.
        hold=1; send=1; rx_data={wr(1),64'd0,wr(0,1)};
        @(negedge clk); rx_data=0; repeat(4) @(negedge clk);
        // The first two free slots must carry NAK 1 then ACK 1 despite competing writes.
        hold=0; repeat(2) @(negedge clk);
        if (responses!=3 || sent) $fatal(1,"responses=%0d local writes=%0d",responses,sent);
        repeat(8) @(negedge clk);
        if (responses!=3 || writes!=2 || errors!=1 || duplicates!=1 || sent!=4)
            $fatal(1,"responses=%0d writes=%0d errors=%0d duplicates=%0d sent=%0d",responses,writes,errors,duplicates,sent);
        $display("PASS Gen5 x16: NAK 1 then ACK 1 before four writes, one duplicate pulse");
        $finish;
    end
    initial #5000 $fatal(1,"stalled");
endmodule
