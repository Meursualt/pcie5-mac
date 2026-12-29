// Lost Acks in both directions. The peer completes its
// replay across FFF -> 000 while our own REPLAY_TIMER reaches its limit.
module tb_replay_duplex #(parameter int BURST=1024);
    import pcie_dl_pkg::*;
    localparam int T=1184, FIRST=3584;
    bit clk, rst_n, send;
    bit [3:0] offset;
    bit [511:0] rx_data;
    wire [511:0] tx_data;
    wire [2:0] tx_ready, rx_tlp_valid;
    wire dl_active, outstanding, replay_timeout, recovery_req;
    wire bad_tlp, bad_dllp, framing_error, malformed_tlp, overflow, protocol_error;
    localparam logic [127:0] LOCAL_WRITE=128'h12345678_00100000_0f001000_01000040;
    always #5 clk=!clk;
    pcie_dl #(.LANES(16),.RETRY_DEPTH(4)) dut(
        .clk,.rst_n,.link_up(rst_n),.in_l0(rst_n),.tx_hold(1'b0),.capture_data(rst_n),
        .gen(3'd5),.mps(3'd0),.link_width(5'd16),.pclk_rate(5'd4),
        .symbol_step(rst_n),.tx_take(rst_n),.pause_req(1'b0),.block_offset(offset),
        .rx_valid(rst_n),.block_start(offset==0),.os_boundary(1'b0),.rx_error(1'b0),
        .rx_data,.rx_k(64'b0),.link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),
        .dl_active,.tx_valid({2'b0,send}),.tx_tlp((3*T)'(LOCAL_WRITE)),.tx_dwords(33'd4),
        .tx_ready,.tx_data,.rx_tlp_valid,.rx_ready(3'd7),.pm_valid(1'b0),.pm_type(8'd0),
        .block_tlp(1'b0),.ack_only(1'b0),.aspm_reject(1'b0),.outstanding,
        .replay_timeout,.recovery_req,.bad_tlp,.bad_dllp,.framing_error,.malformed_tlp,.overflow,.protocol_error);

    function automatic logic [63:0] control(input logic [31:0] p);
        return {dllp_crc(p),p,SDP_TOKEN};
    endfunction
    // Count the credits actually advertised on the wire. Each original
    // write costs one header and one data unit. Replay consumes neither.
    bit [7:0] ph;
    bit [11:0] pd;
    wire [31:0] sent=tx_data[47:16];
    bit repeating;
    always @(posedge clk)
        if (tx_data[15:0]==SDP_TOKEN && sent[7:6]!=0 && sent[5:0]==0) begin
            ph={sent[13:8],sent[23:22]};
            pd={sent[19:16],sent[31:24]};
        end
    task automatic put(input int n);
        logic [127:0] body;
        logic [31:0] crc;
        if (!repeating && (ph==8'(n) || pd==12'(n))) $fatal(1,"out of credit at %0d",n);
        body={n,96'h00000000_0f000002_01000040};
        crc=seq_crc(n[11:0]);
        for (int i=0;i<16;i++) crc=crc_byte(crc,body[8*i+:8]);
        rx_data={~crc,body,stp_token(6,n[11:0])};
        @(negedge clk);
    endtask
    int cycles, tail, delay, delivered, duplicates, timeouts, acks, last_ack, longest;
    bit [511:0] original;
    always @(posedge clk) if (rst_n) begin
        cycles++;
        offset<=offset+4;
        if (bad_tlp || bad_dllp || framing_error || malformed_tlp || overflow || protocol_error || recovery_req)
            $fatal(1,"link error");
        if (rx_tlp_valid[0]) delivered++;
        if (dut.duplicate) duplicates++;
        if (replay_timeout) timeouts++;
        if (tx_ready[0]) begin
            original=tx_data;
            tail=cycles*4+1; // 24 bytes, final LCRC byte in Symbol Time 1.
        end else if (dl_active && tx_data[3:0]==4'hf) begin
            if (!tail || tx_data!==original || delay) $fatal(1,"wrong replay");
            delay=cycles*4-tail;
        end
        if (repeating && tx_data[15:0]==SDP_TOKEN && tx_data[23:16]==ACK) begin
            if (tx_data[63:0]!==control(ack_packet(0,12'(FIRST+BURST-1))) || (cycles-last_ack)*4>144)
                $fatal(1,"late or wrong Ack");
            if ((cycles-last_ack)*4>longest) longest=(cycles-last_ack)*4;
            acks++; last_ack=cycles;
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
        for (int i=0;i<FIRST;i++) put(i);
        rx_data=0; repeat(5) @(negedge clk);
        send=1; @(negedge clk); send=0;
        if (!tail) $fatal(1,"no original write");
        for (int i=FIRST;i<FIRST+BURST;i++) put(i);
        rx_data=0;
        while (cycles*4-tail<26980) @(negedge clk);
        last_ack=cycles; repeating=1;
        for (int i=FIRST;i<FIRST+BURST;i++) put(i);
        rx_data=0; repeat(6) @(negedge clk);
        rx_data=control(ack_packet(0,0)); @(negedge clk); rx_data=0;
        repeat(3) @(negedge clk);
        if (delivered!=FIRST+BURST || duplicates!=BURST || !acks || timeouts!=1 || outstanding ||
            (cycles-last_ack)*4>144 ||
            delay<24000 || delay>31000)
            $fatal(1,"writes=%0d duplicates=%0d Acks=%0d timeout=%0d replay after %0d symbols",
                   delivered,duplicates,acks,timeouts,delay);
        $display("PASS Gen5 x16: FFF to 000, %0d duplicates, %0d Acks, longest Ack gap %0d, replay after %0d symbols",
                 duplicates,acks,longest,delay);
        $finish;
    end
    initial #150000 $fatal(1,"stalled");
endmodule
