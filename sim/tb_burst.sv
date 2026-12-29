// A TLP ends on an x16 beat boundary. Its EDB decision and three more
// packets arrive together. The source deliberately disregards NP credits.
module tb_burst;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit clk, rst_n;
    bit [3:0] offset;
    bit [511:0] rx_data;
    bit [2:0] rx_ready;
    wire dl_active, overflow, malformed_tlp, framing_error, bad_tlp, bad_dllp;
    wire [2:0] rx_tlp_valid;
    wire [3*T-1:0] rx_tlp;
    int reads, completions, excess, last_ack=-1;
    always #5 clk=!clk;
    pcie_dl #(.LANES(16),.PIPE_WIDTH(32),.RX_DEPTH(2),.CPL_DEPTH(2)) dut(
        .clk,.rst_n,.link_up(rst_n),.in_l0(rst_n),.tx_hold(1'b0),.capture_data(rst_n),
        .gen(3'd5),.mps(3'd0),.link_width(5'd16),.pclk_rate(5'd4),
        .symbol_step(rst_n),.tx_take(rst_n),.pause_req(1'b0),.block_offset(offset),
        .rx_valid(rst_n),.block_start(offset==0),.os_boundary(1'b0),.rx_error(1'b0),
        .rx_data,.rx_k(64'b0),.link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),.dl_active,
        .tx_valid(3'd0),.tx_tlp({3*T{1'b0}}),.tx_dwords(33'd0),
        .rx_tlp_valid,.rx_tlp,.rx_ready,.aspm_reject(1'b0),.pm_valid(1'b0),.block_tlp(1'b0),
        .ack_only(1'b0),.pm_type(8'd0),.bad_tlp,.bad_dllp,.framing_error,.overflow,.malformed_tlp);

    function automatic logic [127:0] init_fc(input logic [1:0] phase, cls);
        logic [31:0] p;
        p=fc_packet(phase,cls,2,16,0,0);
        return {64'b0,dllp_crc(p),p,SDP_TOKEN};
    endfunction
    function automatic logic [191:0] frame(input int n);
        logic [127:0] header;
        logic [31:0] crc;
        header=request_header(MRD,n==0 ? 64'h1_00000000 : 64'(4*n),0,16'h100,0,8'(n),1,15,0);
        if (n==4) header=completion_header(header[63:0],16'h200,UR,0,4,0);
        crc=seq_crc(12'(n));
        for (int i=0;i<(n==0 ? 16 : 12);i++) crc=crc_byte(crc,header[i*8+:8]);
        if (n==0) return {~crc,header,stp_token(6,0)};
        return {32'b0,~crc,header[95:0],stp_token(5,12'(n))};
    endfunction
    always @(posedge clk) if (rst_n) begin
        offset<=offset+4;
        if (framing_error || malformed_tlp || bad_tlp || bad_dllp)
            $fatal(1,"unexpected protocol error");
        if (overflow) begin
            if (dut.accept!==4'hf) $fatal(1,"missing TLP boundary");
            excess++;
        end
        if (dut.ack_grant) last_ack=dut.ack_dllp[31:24];
        if (rx_tlp_valid[1] && rx_ready[1]) begin
            if (rx_tlp[T+48+:8]!==(reads<3 ? reads : 6)) $fatal(1,"NP order %0d",reads);
            if (reads==0 && address_of(rx_tlp[T+:128])!==64'h1_00000000) $fatal(1,"4 DW address");
            reads++;
        end
        if (rx_tlp_valid[2] && rx_ready[2]) begin
            if (rx_tlp[2*T+80+:8]!==4) $fatal(1,"Completion tag");
            completions++;
        end
    end
    initial begin
        logic [1023:0] stream;
        repeat(3) @(negedge clk); rst_n=1;
        @(negedge clk);
        rx_data={init_fc(FC1,2),init_fc(FC1,1),init_fc(FC1,0)};
        wait(dut.flow.state==3); @(negedge clk);
        rx_data={init_fc(FC2,2),init_fc(FC2,1),init_fc(FC2,0)};
        wait(dl_active); @(negedge clk);
        stream=frame(0);
        for (int i=1;i<=5;i++) stream[192+160*(i-1)+:160]=160'(frame(i));
        rx_data=stream[511:0]; @(negedge clk);
        rx_data=stream[1023:512]; @(negedge clk);
        rx_ready=7; rx_data=frame(6); @(negedge clk);
        rx_data=0; repeat(10) @(negedge clk);
        if (reads!=4 || completions!=1 || excess!=1 || last_ack!=6 ||
            dut.flow.pool[1].freed_h!==4 || |rx_tlp_valid)
            $fatal(1,"NP=%0d Cpl=%0d overflow=%0d ACK=%0d",reads,completions,excess,last_ack);
        $display("PASS x16: four TLP decisions together, two excess reads discarded, one Completion, ACK 6");
        $finish;
    end
    initial #1000 $fatal(1,"FC initialization stalled");
endmodule
