// Continuous Posted traffic releases a credit on every clock. During a
// PCI-PM request, PM, cumulative ACK and UpdateFC must all make progress.
module tb_dl_priority #(parameter int G=5);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam bit OLD=G<3;
    localparam int LIMIT=G==1 ? 48 : G==2 ? 99 : 144;
    localparam int N=48, T=1184;
    bit clk, rst_n, request, responding;
    bit [3:0] offset;
    bit [511:0] rx_data;
    bit [63:0] rx_k;
    wire dl_active, overflow, malformed_tlp, framing_error, bad_tlp, bad_dllp;
    wire [2:0] rx_tlp_valid;
    wire [511:0] line;
    wire [63:0] keys;
    wire [7:0] pm_type=responding ? PM_ACK : G==2 ? PM_L23 : PM_L1;
    int cycle, first, received, acked, updated, requests, latest, gap, longest;
    always #5 clk=!clk;
    pcie_dl #(.LANES(16),.RX_DEPTH(64)) dut(
        .clk,.rst_n,.link_up(rst_n),.in_l0(rst_n),.capture_data(rst_n),
        .gen(G[2:0]),.mps(3'd0),.link_width(5'd16),.pclk_rate(5'(G-1)),
        .symbol_step(rst_n),.tx_take(rst_n),.pause_req(1'b0),.block_offset(offset),
        .rx_valid(rst_n),.block_start(offset==0),.os_boundary(1'b0),.rx_error(1'b0),
        .rx_data,.rx_k,.feature_enable(1'b0),.extended_sync(1'b0),.dl_active,
        .tx_valid(3'd0),.tx_tlp({3*T{1'b0}}),.tx_dwords(33'd0),
        .rx_tlp_valid,.rx_ready(3'b111),.aspm_reject(1'b0),.pm_valid(request),.block_tlp(request),
        .ack_only(responding),.pm_type,.bad_tlp,.bad_dllp,.framing_error,.overflow,.malformed_tlp,
        .tx_data(line),.tx_k(keys));

    function automatic bit [63:0] control(input bit [31:0] p);
        return OLD ? {END_K,dllp_crc(p),p,SDP} : {dllp_crc(p),p,SDP_TOKEN};
    endfunction
    task automatic credits(input logic [1:0] phase);
        for (int c=0;c<3;c++) begin
            rx_data=control(fc_packet(phase,c,c==2 ? 0 : 64,c==0 ? 512 : c==1 ? 64 : 0,0,0));
            rx_k=OLD ? 16'hff81 : 0;
            if (OLD) rx_data[127:64]={8{PAD}};
            @(negedge clk);
        end
    endtask
    task automatic power_batch;
        // x16 carries four legacy or eight block-encoded DLLPs per beat.
        int slots, stride;
        bit [7:0] kind;
        for (int i=0;i<4;i++) begin
            kind=i==0 ? PM_L1 : i==1 ? PM_L23 : i==2 ? PM_ACK : PM_ASPM;
            rx_data=control(kind); rx_k=OLD ? 16'hff81 : 0;
            if (OLD) rx_data[127:64]={8{PAD}};
            @(negedge clk);
            if ({dut.rx_pm_aspm,dut.rx_pm_ack,dut.rx_pm_l23,dut.rx_pm_l1}!==(4'b1<<i))
                $fatal(1,"wrong flags for isolated PM event %h",kind);
        end
        slots=OLD ? 4 : 8;
        stride=OLD ? 128 : 64;
        request=0;
        for (int alt=0;alt<2;alt++) for (int pos=0;pos<=slots;pos++) begin
            rx_data=0; rx_k=0;
            for (int i=0;i<slots;i++) begin
                kind=i==pos ? (alt ? PM_L23 : PM_L1) :
                     i==pos+1 ? (alt ? PM_L1 : PM_L23) :
                     i%2 ? PM_ACK : PM_ASPM;
                rx_data[stride*i+:64]=control(kind);
                if (OLD) begin
                    rx_data[stride*i+64+:64]={8{PAD}};
                    rx_k[16*i+:16]=16'hff81;
                end
            end
            @(negedge clk);
            if (dut.rx_pm_l1!==(pos<slots && !alt) || dut.rx_pm_l23!==(pos<slots && alt) ||
                dut.rx_pm_ack!==1 || dut.rx_pm_aspm!==1)
                $fatal(1,"parallel PM decode position %0d of %0d",pos,slots);
        end
        rx_data=0; rx_k=0;
        @(negedge clk);
        if (dut.rx_pm_l1 || dut.rx_pm_l23 || dut.rx_pm_ack || dut.rx_pm_aspm)
            $fatal(1,"stale PM indication");
        $display("PASS PM decode across %0d parallel DLLP positions",slots);
    endtask
    task automatic write_one(input int n);
        bit [127:0] body;
        bit [31:0] crc;
        body=request_header(MWR,64'(4*n),0,16'h100,0,0,1,15,0);
        body[127:96]=32'h80000000+n;
        crc=seq_crc(n);
        for (int j=0;j<16;j++) crc=crc_byte(crc,body[j*8+:8]);
        rx_data=OLD ? {{8{PAD}},END_K,~crc,body,n[7:0],8'b0,STP} :
                       {~crc,body,stp_token(6,n)};
        rx_k=OLD ? 32'hff800001 : 0;
        @(negedge clk);
    endtask
    always @(posedge clk) if (rst_n) begin
        bit [31:0] p;
        int delta, number;
        offset<=offset+4;
        cycle++;
        if (overflow || malformed_tlp || framing_error || bad_tlp || bad_dllp)
            $fatal(1,"unexpected receive error");
        if (rx_tlp_valid[0]) received++;
        // At x16 a DLLP occupies one symbol time. Count every
        // intervening idle symbol, excluding only the DLLP itself.
        if (request && requests>0) begin
            gap+=(|line ? 3 : 4);
            if (gap>longest) longest=gap;
            if (gap>(OLD ? 8 : 32)) $fatal(1,"PM gap %0d symbols, cycle %0d",gap,cycle);
        end
        if (responding && (line[63:0]!==control(PM_ACK) || !dut.pm_ready))
            $fatal(1,"PM response interrupted at cycle %0d",cycle);
        if (dl_active && |line) begin
            p=OLD ? line[39:8] : line[47:16];
            if (line[63:0]!==control(p) || keys!==(OLD ? 64'hff81 : 0))
                $fatal(1,"bad control frame");
            if (p[7:0]==pm_type && request) begin
                requests++; gap=0;
            end else if (p[7:0]==ACK) begin
                delta=4*(cycle-first-acked)-1;
                if (delta>latest) latest=delta;
                number={p[19:16],p[31:24]};
                if (delta>LIMIT || number<acked || number>=N)
                    $fatal(1,"late or invalid ACK");
                acked=number+1;
            end else if (p[7:0]==8'h80) begin
                updated={p[13:8],p[23:22]}-64;
                if (p!==fc_packet(UPDATE,POSTED,64+updated,512+updated,0,0) || updated>received)
                    $fatal(1,"wrong UpdateFC-P");
            end else $fatal(1,"unexpected DLLP %h",p);
        end
    end
    initial begin
        repeat(2) @(negedge clk); rst_n=1;
        wait(dut.flow.state==2); @(negedge clk);
        credits(FC1); credits(FC2);
        rx_data=0; rx_k=0;
        wait(dl_active); @(negedge clk);
        first=cycle+1;
        for (int i=0;i<N;i++) begin
            request=i>=8;
            // Hold the response priority across both an ACK deadline
            // and a credit update, then release it and check both drains.
            responding=i>=16 && i<16+(OLD ? 6 : 10);
            write_one(i);
        end
        if (!requests || acked<=8 || updated<=8) $fatal(1,"starvation during continuous release");
        rx_data=0; rx_k=0;
        repeat(14) @(negedge clk);
        if (received!=N || acked!=N || updated!=N) $fatal(1,"not drained");
        power_batch();
        $display("PASS Gen%0d x16: %0d writes, PM %h sent %0d times, max idle %0d, all credits returned, max ACK %0d/%0d",
                 G,N,pm_type,requests,longest,latest,LIMIT);
        $finish;
    end
    initial #1400 $fatal(1,"initialization timeout");
endmodule
