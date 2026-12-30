// Gen1 x2 W32. Both sides lose Acks, but UpdateFC continues to arrive.
// The peer replays 512 one-DW writes while our own replay becomes due.
module tb_dupe_replay #(parameter int M=2048, L=2, parameter bit LOWER=0);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int N=512, T=8*(M+20), LIMIT=LOWER ? 128 : M/2+33;
    bit clk, rst_n, send, repeating;
    bit [63:0] rx_data;
    bit [7:0] rx_k, ph;
    bit [11:0] pd;
    wire [32*L-1:0] tx_bus;
    wire [4*L-1:0] tx_keys;
    wire [63:0] tx_data=tx_bus[63:0];
    wire [7:0] tx_k=tx_keys[7:0];
    wire [2:0] tx_ready, rx_tlp_valid;
    wire [3*T-1:0] rx_tlp;
    wire dl_active, outstanding, replay_timeout, recovery_req, bad_tlp, bad_dllp;
    wire framing_error, malformed_tlp, overflow, protocol_error, fc_error;
    int beat, part, copies, tail, delay, timeouts, delivered, oldest, worst, acks;
    // Non-SRIS, 106 writes + one SKP = 1276 Symbol Times (4.2.7.3).
    // At the DL boundary the two PHYs remove/insert SKP two beats apart.
    wire rx_valid=rst_n && beat%319!=0;
    wire tx_take=rst_n && beat%319!=2;
    always #8 clk=!clk;

    function automatic logic [127:0] body(input int n, input bit peer);
        body=request_header(MWR,64'(4*n),0,peer ? 16'h200 : 16'h100,0,0,1,15,0);
        body[127:96]=32'h12340000+n;
    endfunction
    function automatic logic [191:0] frame(input int n, input bit peer);
        logic [127:0] packet;
        logic [31:0] crc;
        packet=body(n,peer);
        crc=seq_crc(n[11:0]);
        for (int i=0;i<16;i++) crc=crc_byte(crc,packet[8*i+:8]);
        return {END_K,~crc,packet,n[7:0],4'b0,n[11:8],STP};
    endfunction
    function automatic logic [63:0] control(input logic [31:0] p);
        return {END_K,dllp_crc(p),p,SDP};
    endfunction
    wire [191:0] expected=frame(0,0);
    pcie_dl #(.LANES(L),.MAX_PAYLOAD(M),.CPL_DEPTH(2),.RETRY_DEPTH(2)) dut(
        .clk,.rst_n,.link_up(rst_n),.in_l0(rst_n),.tx_hold(1'b0),.capture_data(rst_n),
        .gen(3'd1),.mps(LOWER && repeating ? 3'd0 : 3'($clog2(M/128))),.link_width(5'd2),.pclk_rate(5'd0),
        .symbol_step(rst_n),.tx_take,.pause_req(1'b0),.block_offset(4'd0),
        .rx_valid,.block_start(1'b0),.os_boundary(1'b0),.rx_error(1'b0),
        .rx_data((32*L)'(rx_data)),.rx_k((4*L)'(rx_k)),
        .link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),.dl_active,
        .tx_valid({2'b0,send}),.tx_tlp((3*T)'(body(0,0))),.tx_dwords(33'd4),.tx_ready,
        .tx_data(tx_bus),.tx_k(tx_keys),.rx_tlp_valid,.rx_tlp,.rx_ready(3'd7),.posted_cfg(1'b0),.io_cfg(42'd0),
        .pm_valid(1'b0),.pm_type(8'd0),.block_tlp(1'b0),.ack_only(1'b0),.aspm_reject(1'b0),
        .outstanding,.replay_timeout,.recovery_req,.bad_tlp,.bad_dllp,.framing_error,
        .malformed_tlp,.overflow,.protocol_error,.fc_error);

    always @(posedge clk) if (rst_n) begin
        logic [31:0] p;
        beat<=beat+1;
        if (bad_tlp || bad_dllp || framing_error || malformed_tlp || overflow ||
            protocol_error || fc_error || recovery_req) $fatal(1,"link error");
        if (replay_timeout) timeouts++;
        if (rx_tlp_valid[0]) begin
            if (repeating || rx_tlp[127:0]!==body(delivered,1)) $fatal(1,"delivery %0d",delivered);
            delivered++;
        end
        if (!tx_take) begin
            if (part) $fatal(1,"SKP inside a local write");
        end else if (part || (tx_k[0] && tx_data[7:0]==STP)) begin
            if (tx_data!==expected[64*part+:64] || tx_k!==(part==0 ? 1 : part==1 ? 0 : 128))
                $fatal(1,"wrong original or replay");
            if (!part && copies==1) delay=4*beat-tail;
            part++;
            if (part==3) begin
                if (!copies) tail=4*beat+3;
                part=0; copies++;
            end
        end else if (tx_k[0] && tx_data[7:0]==SDP) begin
            p=tx_data[39:8];
            if (p[7:0]==NAK || tx_k!==8'h81 || tx_data!==control(p)) $fatal(1,"bad DLLP");
            if (p[7:6]!=0 && p[5:0]==0) begin
                ph={p[13:8],p[23:22]}; pd={p[19:16],p[31:24]};
            end
            if (repeating && p[7:0]==ACK) begin
                if (p!==ack_packet(0,N-1) || !oldest) $fatal(1,"unexpected duplicate Ack");
                if (4*beat-oldest>worst) worst=4*beat-oldest;
                oldest=0; acks++;
            end
        end else if ({tx_k,tx_data}!==0) $fatal(1,"invalid Idle");
        // The SDP in slot zero precedes a simultaneous END in slot three.
        if (repeating && rx_valid && rx_k[7] && rx_data[63:56]==END_K && rx_k[0]==0 && !oldest)
            oldest=4*beat+3;
    end

    task automatic train;
        logic [191:0] packet;
        for (int n=0;n<N;n++) begin
            if (!rx_valid) @(negedge clk);
            if (!repeating && (ph==8'(n) || pd==12'(n))) $fatal(1,"no Posted credit at %0d",n);
            packet=frame(n,1);
            for (int i=0;i<3;i++) begin
                if (!rx_valid) $fatal(1,"SKP inside a peer write");
                rx_data=packet[64*i+:64]; rx_k=i==0 ? 1 : i==1 ? 0 : 128;
                @(negedge clk);
            end
        end
        rx_data=0; rx_k=0;
    endtask
    task automatic dllp(input logic [31:0] p);
        if (!rx_valid) @(negedge clk);
        rx_data=control(p); rx_k=8'h81;
        @(negedge clk); rx_data=0; rx_k=0;
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1; @(negedge clk);
        dllp(fc_packet(FC1,POSTED,8,512,0,0));
        dllp(fc_packet(FC1,NONPOSTED,8,8,0,0));
        dllp(fc_packet(FC1,COMPLETION,0,0,0,0));
        dllp(fc_packet(FC2,POSTED,8,512,0,0));
        wait(dl_active); @(negedge clk);
        send=1;
        do @(posedge clk); while (!tx_ready[0]);
        @(negedge clk); send=0;
        while (beat%3!=1) @(negedge clk);
        train();
        // Keep the peer's finite credit pools refreshed while Acks are lost.
        while (4*beat-tail<26000 || (beat%319)%3!=1) begin
            if (beat%1500==100) begin
                dllp(fc_packet(UPDATE,POSTED,9,513,0,0));
                dllp(fc_packet(UPDATE,NONPOSTED,8,8,0,0));
            end else @(negedge clk);
        end
        if (copies!=1 || part) $fatal(1,"replay before competition");
        repeating=1;
        train();
        if (copies==1 && !part) $fatal(1,"no replay during duplicate writes");
        repeat(12) @(negedge clk);
        dllp(ack_packet(0,0));
        repeat(3) @(negedge clk);
        $display("Gen1 x2 of x%0d W32 MPS %0d: replay STP after %0d ST, %0d Acks, longest duplicate END to Ack SDP %0d ST",
                 L,LOWER ? 128 : M,delay,acks,worst);
        if (delivered!=N || copies!=2 || part || outstanding || timeouts!=1 || !acks ||
            oldest || worst>LIMIT || delay<24000 || delay>31000) $fatal(1,"duplex replay");
        $display("PASS %0d writes delivered once, both replay streams drained",N);
        $finish;
    end
    initial #160000 $fatal(1,"stalled");
endmodule
