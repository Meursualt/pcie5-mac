// Gen5. The first write's LCRC ends on a beat boundary. The next beat
// decides whether to keep it and, at x16, three reads right up to EDS.
module tb_rx_tail #(parameter int N=16, parameter bit DAMAGE=0);
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int B=4*N, T=1184; // x8 and x16
    bit clk, rst_n, block_start, os_boundary, rx_valid, drain;
    always #5 clk=!clk;
    bit [3:0] offset;
    bit [8*B-1:0] rx_data;
    wire [8*B-1:0] tx_data;
    wire [2:0] rx_tlp_valid, rx_ready={2'b11,drain};
    wire [3*T-1:0] rx_tlp;
    wire [32:0] rx_dwords;
    wire dl_up, dl_active, bad_tlp, expect_os, received_dllp;
    pcie_dl #(.LANES(N),.PIPE_WIDTH(32)) dut(
        .clk,.rst_n,.link_up(rst_n),.in_l0(rst_n),.tx_hold(1'b0),.capture_data(rst_n),
        .gen(3'd5),.mps(3'd0),.link_width(5'(N)),.pclk_rate(5'd4),
        .symbol_step(rst_n),.tx_take(rst_n),.pause_req(1'b0),.block_offset(offset),.tx_data,
        .rx_valid,.block_start,.os_boundary,.rx_error(1'b0),.rx_data,.rx_k(B'(0)),
        .link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),.dl_up,.dl_active,
        .tx_valid(3'd0),.tx_tlp((3*T)'(0)),.tx_dwords(33'd0),.posted_cfg(1'b0),.io_cfg(42'd0),
        .rx_tlp_valid,.rx_tlp,.rx_dwords,.rx_ready,.aspm_reject(1'b0),.pm_valid(1'b0),
        .block_tlp(1'b0),.ack_only(1'b0),.pm_type(8'd0),.bad_tlp,.expect_os,.received_dllp);

    function automatic logic [63:0] control(input logic [31:0] p);
        return {dllp_crc(p),p,SDP_TOKEN};
    endfunction
    function automatic int words(input int n);
        return n==0 ? 4 : n==4 ? 8 : 3;
    endfunction
    function automatic logic [255:0] body(input int n);
        logic [127:0] h;
        h=request_header(n==0 || n==4 ? MWR : MRD,64'(4*n),0,16'h100,0,n,n==4 ? 5 : 1,15,n==4 ? 15 : 0);
        if (n==4) return {EDS_TOKEN,EDB_TOKEN,32'h01234567,32'h89abcdef,32'h89abacf0,h[95:0]};
        if (n==0) h[127:96]=32'hdecafbad;
        return h;
    endfunction
    bit [2047:0] stream;
    task automatic put(input int pos, n, input bit cancel=0, damage=0);
        logic [255:0] p;
        logic [31:0] c;
        p=body(n);
        c=seq_crc(n);
        stream[8*pos+:32]=stp_token(words(n)+2,n);
        for (int j=0;j<4*words(n);j++) begin
            c=crc_byte(c,p[8*j+:8]);
            stream[8*(pos+4+j)+:8]=p[8*j+:8];
        end
        stream[8*(pos+4+4*words(n))+:32]=cancel ? c : ~c ^ 32'(damage);
        if (cancel) stream[8*(pos+8+4*words(n))+:32]=EDB_TOKEN;
    endtask
    task automatic send;
        rx_valid=1;
        for (int pos=0;pos<256;pos+=B) begin
            block_start=pos%(16*N)==0;
            rx_data=stream[8*pos+:8*B];
            @(negedge clk);
        end
        stream=0; rx_valid=0;
    endtask

    int ack_limit=-1;
    int retired, faults, naks, updates, endings, last_ack=-1, ph=8, nh=8;
    wire [31:0] p=tx_data[47:16];
    wire [7:0] header_credit={p[13:8],p[23:22]};
    wire [11:0] data_credit={p[19:16],p[31:24]};
    wire [3:0] scale={p[15:14],p[21:20]};
    wire [11:0] sn={p[19:16],p[31:24]};
    wire [2:0] pop=rx_tlp_valid & rx_ready;
    always @(posedge clk) if (rst_n) begin
        offset<=offset+4;
        if (dut.bad_dllp || dut.fc_error || dut.overflow || dut.malformed_tlp || dut.recovery_req)
            $fatal(1,"DL error");
        if (bad_tlp) faults++;
        if (dut.deframe.stream_end) begin
            if (dut.tv!=='1 || dut.accept!==(DAMAGE ? (N==16 ? 3 : 0) : (N==16 ? 15 : 3)))
                $fatal(1,"tail valid %b accept %b",dut.tv,dut.accept);
            endings++;
        end
        if (received_dllp && dut.dllps[7:6]==UPDATE) updates++;
        // No local TLPs compete with the response DLLPs. Inspect wire bytes,
        // including credit totals before (not after) this clock's dequeue.
        if (tx_data[15:0]==SDP_TOKEN) begin
            if (tx_data[63:0]!==control(p)) $fatal(1,"DLLP CRC");
            case (p[7:0])
                ACK: begin
                    if (int'(sn)<=last_ack || int'(sn)>ack_limit) $fatal(1,"ACK %d",sn);
                    last_ack=sn;
                end
                NAK: begin
                    if (!DAMAGE || sn!=1) $fatal(1,"NAK %d",sn);
                    naks++;
                end
                8'h80: begin
                    ph=retired==5 ? 10 : 9;
                    if (!retired || scale!==0 || header_credit!==ph || data_credit!==(ph==10 ? 67 : 65))
                        $fatal(1,"UpdateFC-P %h",p);
                end
                8'h90: begin
                    nh=retired>=4 ? 11 : 7+retired;
                    if (retired<2 || scale!==0 || header_credit!==nh || data_credit!==8)
                        $fatal(1,"UpdateFC-NP %h",p);
                end
            endcase
        end
        // Only packets committed before this beat may have been ACKed.
        ack_limit+=$countones(dut.accept);
        if (|pop) begin
            if (retired>4 || pop!==(retired==0 || retired==4 ? 1 : 2)) $fatal(1,"order %d",retired);
            if (rx_tlp[T*pop[1]+:T]!==T'(body(retired)) || rx_dwords[11*pop[1]+:11]!==words(retired))
                $fatal(1,"packet %d",retired);
            retired++;
        end
    end

    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        for (int i=0;i<2;i++) begin
            stream[0+:64]=control(fc_packet(i ? FC2 : FC1,POSTED,8,64,0,0));
            stream[128+:64]=control(fc_packet(i ? FC2 : FC1,NONPOSTED,8,8,0,0));
            stream[256+:64]=control(fc_packet(i ? FC2 : FC1,COMPLETION,0,0,0,0));
            send();
            wait(i ? dl_active : dl_up); @(negedge clk);
        end
        stream[160*8+:64]=control(fc_packet(UPDATE,POSTED,8,64,0,0));
        put(168,0); put(192,1); put(212,2,0,DAMAGE); put(232,3);
        stream[252*8+:32]=EDS_TOKEN;
        send();
        if (!expect_os) $fatal(1,"missing EDS");
        os_boundary=1; @(negedge clk); os_boundary=0; // SKP at the DL boundary
        repeat(5) @(negedge clk);
        if (expect_os || endings!=1 || faults!=DAMAGE || naks!=DAMAGE || (!DAMAGE && last_ack!=3))
            $fatal(1,"tail ACK=%d NAK=%d bad=%d",last_ack,naks,faults);
        // Leave the blocked write at the head even after the ACK or NAK.
        repeat(37) @(negedge clk);
        if (DAMAGE) begin put(0,2); put(20,3); end
        put(48,4,1);
        stream[92*8+:64]=control(fc_packet(UPDATE,NONPOSTED,8,8,0,0));
        put(100,4);
        send();
        repeat(5) @(negedge clk);
        if (rx_tlp_valid!==1 || retired || last_ack!=4 || updates!=2 || ph!=8 || nh!=8)
            $fatal(1,"blocked delivery or early credits");
        // The three reads must wait for write 0 but not the later write 4.
        drain=1; @(negedge clk); drain=0;
        repeat(3) @(negedge clk);
        if (retired!=4 || rx_tlp_valid!==1) $fatal(1,"NP behind later Posted");
        drain=1; repeat(6) @(negedge clk);
        if (retired!=5 || rx_tlp_valid!==0 || faults!=DAMAGE || naks!=DAMAGE || ph!=10 || nh!=11)
            $fatal(1,"delivery %d PH=%d NPH=%d",retired,ph,nh);
        $display("PASS Gen5 x%0d EDS damage=%b NAK=%0d ACK=%0d P=10/67 NP=11/8",N,DAMAGE,naks,last_ack);
        $finish;
    end
    initial #2000 $fatal(1,"timeout");
endmodule
