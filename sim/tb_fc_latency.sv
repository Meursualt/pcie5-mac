// Gen1 x1 loopback. Exhaust both header pools, then free both while two
// 512 B Completions compete for the link (Base 5.0 Table 2-46).
module tb_fc_latency;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int T=8*(512+20);
    bit clk, rst_n, pause_req;
    bit [2:0] tx_valid, rx_ready;
    bit [3*T-1:0] tx_tlp;
    wire [2:0] tx_ready, rx_tlp_valid;
    wire [31:0] tx_data;
    wire [3:0] tx_k;
    wire dl_active, outstanding, overflow, recovery_req, bad_tlp, bad_dllp;
    logic [31:0] rx_data;
    logic [3:0] rx_k;
    int cycle, last_fc, completed, errors, mode;
    int freed[0:1], updates[0:1], oldest[0:1], latency[0:1];
    logic [31:0] expected;
    always #5 clk=!clk;
    pcie_dl #(.LANES(1),.MAX_PAYLOAD(512),.RX_DEPTH(2),.CPL_DEPTH(2)) dut(
        .clk,.rst_n,.link_up(rst_n),.in_l0(rst_n),.tx_hold(1'b0),.capture_data(rst_n),
        .gen(3'd1),.mps(3'd2),.link_width(5'd1),.pclk_rate(5'd0),
        .symbol_step(rst_n),.tx_take(rst_n),.pause_req,.block_offset(4'd0),
        .tx_data,.tx_k,.rx_valid(rst_n),.block_start(1'b0),.os_boundary(1'b0),.rx_error(1'b0),
        .rx_data,.rx_k,.link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),
        .tx_valid,.tx_tlp,.tx_dwords({11'd131,11'd3,11'd4}),.tx_ready,.rx_tlp_valid,.rx_ready,
        .pm_valid(1'b0),.block_tlp(1'b0),.ack_only(1'b0),.aspm_reject(1'b0),.pm_type(8'd0),
        .dl_active,.outstanding,.overflow,.recovery_req,.bad_tlp,.bad_dllp);

    always @(posedge clk) begin
        rx_data<=tx_data;
        rx_k<=tx_k;
        cycle++;
        if (rst_n && (overflow || recovery_req || bad_tlp || bad_dllp)) $fatal(1,"link error");
        if (rx_tlp_valid[2] && rx_ready[2]) completed++;
        if (rx_k[0] && rx_data[7:0]==SDP && rx_data[15:14]==UPDATE &&
            {tx_data,rx_data}!=={END_K,dllp_crc(expected),expected,SDP}) $fatal(1,"wrong cumulative update");
        if (tx_k[0] && tx_data[7:0]==SDP && tx_data[15:14]==UPDATE) begin
            bit c;
            c=tx_data[12];
            expected=fc_packet(UPDATE,c,2+freed[c],c ? 2 : 64+freed[c],0,0);
            if (!oldest[c]) $fatal(1,"unsolicited credit update");
            if (!updates[c]) latency[c]=4*(cycle-oldest[c]);
            if (4*(cycle-oldest[c])>559) begin
                $display("mode %0d: class %0d waited %0d symbols",mode,c,4*(cycle-oldest[c]));
                errors++;
            end
            // A fresh P after a grant must wait its normal 12 symbols
            // while a Completion is pending. The grant beat is excluded.
            if (!c && updates[0] && tx_valid[2] && cycle-last_fc<4) begin
                $display("mode %0d: repeated P displaced a Completion",mode);
                errors++;
            end
            last_fc=cycle;
            oldest[c]=0;
            updates[c]++;
        end
        for (int c=0;c<2;c++)
            if (rx_tlp_valid[c] && rx_ready[c]) begin
                if (!oldest[c]) oldest[c]=cycle;
                freed[c]++;
            end
    end
    task automatic send(input int c);
        tx_valid=1<<c;
        do @(posedge clk); while (!tx_ready[c]);
        @(negedge clk);
        tx_valid=0;
    endtask
    task automatic run;
        rst_n=0; rx_ready=0; completed=0;
        for (int c=0;c<2;c++) begin
            freed[c]=0; updates[c]=0; latency[c]=0;
        end
        repeat(3) @(negedge clk); rst_n=1;
        wait(dl_active); @(negedge clk);
        // Both reads precede the writes so both queue heads can retire together.
        for (int i=0;i<2;i++) begin
            tx_tlp[T+:128]=request_header(MRD,512*i,0,16'h100,0,i,128,15,15);
            send(NONPOSTED);
        end
        for (int i=0;i<2;i++) begin
            tx_tlp[127:0]=request_header(MWR,1024+4*i,0,16'h100,0,0,1,15,0);
            send(POSTED);
            if (!i) begin wait(!outstanding); @(negedge clk); end
        end
        if (mode==1) repeat(2) @(negedge clk); // Three beats left in the write.
        else begin wait(!outstanding); @(negedge clk); end
        if (rx_tlp_valid!==3 || dut.credit_ok[1:0]!==0) $fatal(1,"expected two exhausted pools");
        if (mode==2) begin
            rx_ready=2;
            wait(dut.credit_ok[1]); @(negedge clk);
        end
        rx_ready=mode==2 ? 5 : 7;
        if (mode==1) begin
            @(negedge clk); rx_ready=4;
            repeat(3) @(negedge clk); // Let the first update fill the idle slot.
        end
        tx_tlp[2*T+:96]=completion_header({8'hff,8'd0,tx_tlp[T+:48]},0,SC,128,512,0);
        send(COMPLETION);
        if (mode==1) begin
            wait(!outstanding); @(negedge clk); rx_ready=7;
        end
        if (mode>=2) begin
            rx_ready=4;
            repeat(132) @(negedge clk);
            rx_ready=mode==2 ? 5 : 7; // Another release on the first P grant.
            @(negedge clk);
            if (mode==4) begin
                @(negedge clk);
                pause_req=1; repeat(2) @(negedge clk); pause_req=0;
            end
        end
        tx_tlp[2*T+:96]=completion_header(tx_tlp[T+:64],0,SC,128,512,0);
        send(COMPLETION);
        wait(!outstanding && completed==2); @(negedge clk);
        if (oldest[0] || oldest[1] || dut.credit_ok!==7 || freed[0]!=2 || freed[1]!=2) errors++;
        $display("mode %0d: first UpdateFC-P/NP %0d/%0d symbols, total %0d/%0d",mode,latency[0],latency[1],updates[0],updates[1]);
    endtask
    initial begin
        for (mode=0;mode<5;mode++) run();
        if (errors) $fatal(1,"%0d FC latency or arbitration failures",errors);
        $display("PASS Gen1 x1: two 512 B Completions, simultaneous, early, repeated and paused UpdateFC");
        $finish;
    end
    initial #30000 $fatal(1,"FC latency timeout");
endmodule
