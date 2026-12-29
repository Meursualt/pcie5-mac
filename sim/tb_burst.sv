// A TLP ends on an x16 beat boundary. Its EDB decision and three more
// packets arrive together. The source deliberately disregards NP credits.
module tb_burst #(parameter int FORMAT_GEN=0);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    localparam int G=FORMAT_GEN ? FORMAT_GEN : 5;
    localparam bit LEGACY=G<3;
    bit clk, rst_n;
    bit [3:0] offset;
    bit [511:0] rx_data;
    bit [63:0] rx_k;
    bit [2:0] rx_ready;
    wire dl_active, overflow, malformed_tlp, framing_error, bad_tlp, bad_dllp;
    wire [2:0] rx_tlp_valid;
    wire [3*T-1:0] rx_tlp;
    int reads, completions, excess, last_ack=-1, rejected, paired;
    logic [159:0] expected[0:1];
    always #5 clk=!clk;
    pcie_dl #(.LANES(16),.PIPE_WIDTH(32),.RX_DEPTH(2),.CPL_DEPTH(2)) dut(
        .clk,.rst_n,.link_up(rst_n),.in_l0(rst_n),.tx_hold(1'b0),.capture_data(rst_n),
        .gen(3'(G)),.mps(3'd0),.link_width(5'd16),.pclk_rate(5'(G-1)),
        .symbol_step(rst_n),.tx_take(rst_n),.pause_req(1'b0),.block_offset(offset),
        .rx_valid(rst_n),.block_start(offset==0),.os_boundary(1'b0),.rx_error(1'b0),
        .rx_data,.rx_k,.link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),.dl_active,
        .tx_valid(3'd0),.tx_tlp({3*T{1'b0}}),.tx_dwords(33'd0),
        .rx_tlp_valid,.rx_tlp,.rx_ready,.aspm_reject(1'b0),.pm_valid(1'b0),.block_tlp(1'b0),
        .ack_only(1'b0),.pm_type(8'd0),.bad_tlp,.bad_dllp,.framing_error,.overflow,.malformed_tlp);

    function automatic logic [127:0] init_fc(input logic [1:0] phase, cls);
        logic [31:0] p;
        p=fc_packet(phase,cls,2,16,0,0);
        if (LEGACY) return {{8{PAD}},END_K,dllp_crc(p),p,SDP};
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
        if (framing_error || bad_tlp || bad_dllp || dut.recovery_req || (!FORMAT_GEN && malformed_tlp))
            $fatal(1,"unexpected protocol error");
        if (malformed_tlp) rejected++;
        // Count adjacent slots on one beat, independent of queue drain timing.
        if (|((dut.store.reject<<1) & dut.store.pushes[NONPOSTED])) paired++;
        if (overflow) begin
            if (dut.accept!==4'hf) $fatal(1,"missing TLP boundary");
            excess++;
        end
        if (dut.ack_grant) begin
            if (dut.ack_dllp[7:0]!=ACK) $fatal(1,"NAK for intact TLP");
            last_ack={dut.ack_dllp[19:16],dut.ack_dllp[31:24]};
        end
        if (FORMAT_GEN && (rx_tlp_valid & 3'b101)) $fatal(1,"unexpected P or Cpl");
        if (rx_tlp_valid[1] && rx_ready[1]) begin
            if (FORMAT_GEN) begin
                if (rx_tlp[T+:T]!==T'(expected[reads%2]) || dut.rx_dwords[21:11]!==(reads%2 ? 5 : 3))
                    $fatal(1,"neighbour %0d changed",reads);
            end else begin
                if (rx_tlp[T+48+:8]!==(reads<3 ? reads : 6)) $fatal(1,"NP order %0d",reads);
                if (reads==0 && address_of(rx_tlp[T+:128])!==64'h1_00000000) $fatal(1,"4 DW address");
            end
            reads++;
        end
        if (rx_tlp_valid[2] && rx_ready[2]) begin
            if (rx_tlp[2*T+80+:8]!==4) $fatal(1,"Completion tag");
            completions++;
        end
    end
    // One rejected TLP between two reads. The last read has reserved PH
    // bits set and a Digest that looks like EDB. Vary the beat crossing.
    task automatic formats;
        logic [1023:0] stream;
        logic [127:0] keys;
        logic [159:0] body;
        logic [31:0] crc;
        logic [11:0] n;
        logic [7:0] fmt;
        int pos, dw;
        rx_ready=7;
        for (int i=0;i<132;i++) begin
            fmt=i<128 ? 8'(128+i) : i==128 ? 8'h03 : i==129 ? 8'h2a : i==130 ? 8'h1b : 8'h5b;
            stream=0; keys=0; pos=16*((i+2)%4);
            for (int j=0;j<3;j++) begin
                n=12'(3*i+j);
                body=request_header(MRD,{31'b0,j==2,32'(4*n)},0,16'h100,0,n[7:0],1,15,0);
                {body[15],body[11]}=n[9:8]+2'd1;
                dw=3;
                if (j==1) begin
                    if (fmt[7:5]==4) begin
                        body={body[95:0],24'b0,fmt};
                        if (fmt==8'h90) begin
                            // 2.2.7.1. TH=1, Steering Tag 34A5h, PH=Target.
                            body[40]=1; body[15:8]=8'h34; body[95:88]=8'ha5; body[121:120]=2;
                        end
                        dw=4;
                    end else begin
                        body[7:0]=fmt;
                        dw=3+fmt[5]+fmt[6];
                    end
                end else begin
                    if (j==2) begin
                        body[23]=1; body[121:120]=3; body[159:128]=EDB_TOKEN; dw=5;
                    end
                    expected[j/2]=body;
                end
                crc=seq_crc(n);
                for (int b=0;b<4*dw;b++) crc=crc_byte(crc,body[8*b+:8]);
                if (LEGACY) begin
                    stream[8*pos+:24]={n[7:0],4'b0,n[11:8],STP};
                    keys[pos]=1; pos+=3;
                end else begin
                    stream[8*pos+:32]=stp_token(11'(dw+2),n); pos+=4;
                end
                for (int k=0;k<dw;k++) stream[8*pos+32*k+:32]=body[32*k+:32];
                pos+=4*dw;
                stream[8*pos+:32]=~crc; pos+=4;
                if (LEGACY) begin stream[8*pos+:8]=END_K; keys[pos]=1; pos++; end
            end
            if (LEGACY) while (pos%16) begin stream[8*pos+:8]=PAD; keys[pos]=1; pos++; end
            for (int k=0;k<2;k++) begin
                rx_data=stream[512*k+:512]; rx_k=keys[64*k+:64]; @(negedge clk);
            end
            rx_data=0; rx_k=0; repeat(8) @(negedge clk);
            // 2.3 permits skipping FC for unambiguous malformed TLPs.
            // This implementation rejects all these encodings at enqueue.
            if (!dl_active || rejected!=i+1 || reads!=2*i+2 || last_ack!=n || excess ||
                dut.flow.pool[1].freed_h!==reads || dut.flow.pool[0].freed_h!==0 ||
                dut.flow.pool[0].freed_d!==0 || dut.flow.pool[1].freed_d!==0)
                $fatal(1,"Gen%0d fmt=%h rejected=%0d reads=%0d ACK=%0d",G,fmt,rejected,reads,last_ack);
        end
        $display("PASS Gen%0d x16: 132 rejected encodings, 264 reads, ACK %0d, %0d same-beat reject/read",G,last_ack,paired);
    endtask
    initial begin
        logic [1023:0] stream;
        repeat(3) @(negedge clk); rst_n=1;
        @(negedge clk);
        if (LEGACY) rx_k={16'b0,{3{16'hff81}}};
        rx_data={init_fc(FC1,2),init_fc(FC1,1),init_fc(FC1,0)};
        wait(dut.flow.state==3); @(negedge clk);
        rx_data={init_fc(FC2,2),init_fc(FC2,1),init_fc(FC2,0)};
        wait(dl_active); @(negedge clk);
        if (FORMAT_GEN) begin formats(); $finish; end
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
    initial #20000 $fatal(1,"burst timeout");
endmodule
