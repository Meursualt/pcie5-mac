// Two trains of 64 reads at line rate. A Nak separates the trains.
// The central 64 reads use 3 DW headers. The outer bursts alternate 3/4 DW.
// At x8 W32 up to two reads end per beat but only one leaves the NP queue.
// Gen1 x2 W32, x4 W16/32, x8 W8/16/32 or x16 W8. MPS 512 to 4096 B.
module tb_ack_stream #(parameter int L=4, W=32, M=512);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int B=L*W/8, T=8*(M+20), DEPTH=64, N=32;
    // Base 5.0 Table 3-7, x8 and x16 share the same limits for MPS >= 512.
    localparam int LIMIT=L>=8 ? M/8+22 : M/L+(L==2 ? 33 : 26);
    bit clk, rst_n, send;
    int tick, last[4*N], worst;
    bit [8*B-1:0] rx_data;
    bit [B-1:0] rx_k;
    wire [8*B-1:0] tx_data;
    wire [B-1:0] tx_k;
    wire [2:0] tx_ready, rx_tlp_valid;
    wire [3*T-1:0] rx_tlp;
    wire [32:0] rx_dwords;
    wire dl_active, outstanding, overflow, malformed_tlp, framing_error, bad_tlp, bad_dllp;
    wire recovery_req, protocol_error, replay_timeout, fc_error;
    int offered, delivered, acked, returned, issued, writes, replays;
    int retry_from=-1, remaining, part;
    logic [191:0] observed;
    always #(W/4) clk=!clk;

    function automatic bit wide_read(input int n);
        return n[0] && (n<N || n>=3*N);
    endfunction
    function automatic logic [127:0] body(input int n, input bit wr);
        logic [63:0] addr;
        addr={31'd0,!wr && wide_read(n),32'(4*n)};
        body=request_header(wr ? MWR : MRD,addr,0,wr ? 16'h100 : 16'h200,0,
                            wr ? 8'd0 : n[7:0],1,15,0);
        if (wr) body[127:96]=32'hcafe0000+n;
    endfunction
    function automatic logic [191:0] frame(input int n, input bit wr);
        logic [127:0] payload;
        logic [31:0] crc;
        int bytes;
        payload=body(n,wr);
        bytes=wr || wide_read(n) ? 16 : 12;
        crc=seq_crc(n[11:0]);
        for (int i=0;i<bytes;i++) crc=crc_byte(crc,payload[8*i+:8]);
        frame={40'd0,payload,n[7:0],4'd0,n[11:8],STP};
        frame[24+8*bytes+:40]={END_K,~crc};
    endfunction
    function automatic logic [63:0] control(input logic [31:0] p);
        return {END_K,dllp_crc(p),p,SDP};
    endfunction

    pcie_dl #(.LANES(L),.PIPE_WIDTH(W),.MAX_PAYLOAD(M),.RX_DEPTH(DEPTH),
              .CPL_DEPTH(2),.RETRY_DEPTH(64)) dut(
        .clk,.rst_n,.link_up(rst_n),.in_l0(rst_n),.tx_hold(1'b0),.capture_data(rst_n),
        .gen(3'd1),.mps(3'($clog2(M/128))),.link_width(5'(L)),.pclk_rate(5'($clog2(32/W))),
        .symbol_step(rst_n),.tx_take(rst_n),.pause_req(1'b0),.block_offset(4'd0),
        .rx_valid(rst_n),.block_start(1'b0),.os_boundary(1'b0),.rx_error(1'b0),
        .rx_data,.rx_k,.tx_data,.tx_k,.link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),
        .dl_active,.tx_valid({2'b0,send}),.tx_tlp((3*T)'(body(issued,1))),.tx_dwords(33'd4),.tx_ready,
        .rx_tlp_valid,.rx_tlp,.rx_dwords,.rx_ready(3'd7),.posted_cfg(1'b0),.io_cfg(42'd0),
        .pm_valid(1'b0),.block_tlp(1'b0),.ack_only(1'b0),.aspm_reject(1'b0),.pm_type(8'd0),
        .outstanding,.bad_tlp,.bad_dllp,.framing_error,.overflow,.malformed_tlp,
        .recovery_req,.protocol_error,.replay_timeout,.fc_error);

    // Every outbound frame is either an 8 B DLLP or a 24 B write.
    task automatic inspect(input logic [63:0] data, input logic [7:0] k, input int offset);
        logic [31:0] p;
        int n;
        if (part || (k[0] && data[7:0]==STP)) begin
            if (k!==(part==0 ? 8'h01 : part==1 ? 8'h00 : 8'h80)) $fatal(1,"MWr framing");
            if (B>=16 && !part && int'({data[11:8],data[23:16]})==retry_from &&
                !replays && acked==offered)
                $fatal(1,"no pending read at replay STP");
            observed[64*part+:64]=data;
            part++;
            if (part==3) begin
                part=0;
                n={observed[11:8],observed[23:16]};
                if (observed!==frame(n,1)) $fatal(1,"corrupt MWr %0d",n);
                if (n==retry_from && !replays) remaining=writes-retry_from;
                if (remaining) begin
                    if (n!=retry_from+replays) $fatal(1,"wrong replay %0d",n);
                    remaining--; replays++;
                end else begin
                    if (n!=writes) $fatal(1,"expected MWr %0d, got %0d",writes,n);
                    writes++;
                end
            end
        end else if ({k,data}===0 || {k,data}==={8'hff,{8{PAD}}}) begin
            // An unoccupied half-row after K.END must be K.PAD.
            if (k[0]!=(L==16 && offset==8 && tx_k[7])) $fatal(1,"misplaced PAD");
        end else begin
            p=data[39:8];
            if (k!==8'h81 || data!==control(p)) $fatal(1,"bad DLLP %h",data);
            if (p[7:0]==ACK) begin
                n={p[19:16],p[31:24]};
                if (n<acked || n>=offered || p!==ack_packet(0,n)) $fatal(1,"invalid ACK %0d",n);
                for (int i=acked;i<=n;i++) begin
                    int age;
                    age=tick+offset/L-last[i];
                    if (age<=0 || age>LIMIT) $fatal(1,"Ack %0d after %0d ST",i,age);
                    if (age>worst) worst=age;
                end
                acked=n+1;
            end else begin
                n=int'({p[13:8],p[23:22]})-DEPTH;
                if (n<=returned || n>delivered || p!==fc_packet(UPDATE,NONPOSTED,DEPTH+n,DEPTH,0,0))
                    $fatal(1,"invalid UpdateFC-NP %h after %0d reads",p,delivered);
                returned=n;
            end
        end
    endtask
    always @(posedge clk) if (rst_n) begin
        if (overflow || malformed_tlp || framing_error || bad_tlp || bad_dllp ||
            recovery_req || protocol_error || replay_timeout || fc_error) $fatal(1,"link error");
        if (tx_ready[0]) issued<=issued+1;
        if (dl_active) for (int i=0;i<B;i+=8) inspect(tx_data[8*i+:64],tx_k[i+:8],i);
        tick<=tick+W/8;
        if (rx_tlp_valid[NONPOSTED]) begin
            if (rx_dwords[11+:11]!==3+wide_read(delivered) || rx_tlp[T+:128]!==body(delivered,0))
                $fatal(1,"MRd order %0d",delivered);
            delivered++;
        end
    end

    task automatic burst;
        bit [192*N-1:0] stream;
        bit [24*N-1:0] keys;
        int start, a, f, w, released, size;
        start=offered; a=acked; f=returned; w=writes; released=delivered;
        for (int i=0;i<N;i++) begin
            stream[8*size+:192]=frame(start+i,0);
            keys[size]=1;
            size+=wide_read(start+i) ? 24 : 20;
            keys[size-1]=1;
        end
        for (int pos=0;pos<size;pos+=B) begin
            rx_data=stream[8*pos+:8*B]; rx_k=keys[pos+:B];
            for (int j=0;j<B;j++) if (rx_k[j]) begin
                if (rx_data[8*j+:8]==END_K) begin
                    last[offered]=tick+j/L;
                    offered++;
                end else if (offered>=DEPTH+returned) $fatal(1,"out of NP credits");
            end
            @(negedge clk);
        end
        if (acked<=start || returned<=released || writes==w)
            $fatal(1,"MRds %0d..%0d advanced ACK by %0d, NP by %0d, MWr by %0d",
                   start,offered-1,acked-a,returned-f,writes-w);
    endtask
    task automatic dllp(input logic [31:0] p);
        rx_data=L==16 ? {{8{PAD}},control(p)} : control(p);
        rx_k=L==16 ? 16'hff81 : 8'h81;
        @(negedge clk); rx_data=0; rx_k=0;
    endtask
    initial begin
        logic [31:0] nak, update;
        repeat(3) @(negedge clk); rst_n=1; @(negedge clk);
        dllp(fc_packet(FC1,POSTED,64,512,0,0));
        dllp(fc_packet(FC1,NONPOSTED,64,64,0,0));
        dllp(fc_packet(FC1,COMPLETION,0,0,0,0));
        dllp(fc_packet(FC2,POSTED,64,512,0,0));
        wait(dl_active); @(negedge clk);
        send=1;
        burst(); burst();
        // Reject the last complete write. Return only the earlier credits.
        retry_from=writes-1;
        nak=ack_packet(1,retry_from-1);
        update=fc_packet(UPDATE,POSTED,64+retry_from,512+retry_from,0,0);
        if (B==8) begin
            dllp(nak); dllp(update);
        end else begin
            rx_data={control(update),control(nak)}; rx_k=16'h8181;
            @(negedge clk);
        end
        burst();
        if (!replays || remaining) $fatal(1,"replay starved by reads");
        burst();
        send=0; rx_data=0; rx_k=0;
        repeat(3) @(negedge clk);
        if (part || writes!=issued) $fatal(1,"incomplete MWr or replay");
        dllp(ack_packet(0,writes-1));
        repeat(DEPTH) @(negedge clk);
        if (outstanding || delivered!=4*N || acked!=4*N || returned!=4*N)
            $fatal(1,"drain: delivered %0d, ACK %0d, NP %0d",delivered,acked,returned);
        $display("PASS Gen1 x%0d W%0d MPS %0d: %0d MRds acknowledged and freed, %0d MWrs, %0d replayed, Ack <= %0d ST",
                 L,W,M,delivered,writes,replays,worst);
        $finish;
    end
    initial begin repeat(512) @(posedge clk); $fatal(1,"stalled"); end
endmodule
