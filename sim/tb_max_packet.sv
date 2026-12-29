// One data link with a one-cycle return path. The unscaled 2047-credit
// window accommodates seven 4 KiB writes, the scaled window all eight.
module tb_max_packet #(parameter bit ENABLE_DLF=1, parameter int N=4, G=5);
    import pcie_tlp_pkg::*;
    localparam int T=8*(4096+20);
    localparam int WINDOW=ENABLE_DLF ? 8 : 7;
    bit clk, rst_n, stopped;
    wire running=rst_n && !stopped;
    localparam int RATE=G-1;
    bit [3:0] offset;
    bit [2:0] tx_valid, rx_ready;
    bit [T-1:0] submitted;
    wire [2:0] tx_ready, rx_tlp_valid;
    wire [3*T-1:0] rx_tlp;
    wire [32:0] rx_dwords;
    wire [32*N-1:0] tx_data;
    wire [4*N-1:0] tx_k;
    logic [32*N-1:0] rx_data;
    logic [4*N-1:0] rx_k;
    logic block_start, rx_valid;
    wire dl_active, scaled, outstanding, bad_tlp, bad_dllp, recovery_req, fc_error;
    wire replay_timeout, overflow, protocol_error, malformed_tlp;
    int in_queue, accepted, delivered;
    always #5 clk=!clk;
    pcie_dl #(.MAX_PAYLOAD(4096),.LANES(N),.CPL_DEPTH(4)) dut(
        .clk,.rst_n,.link_up(rst_n),.in_l0(running),.tx_hold(1'b0),.capture_data(running),.gen(G[2:0]),
        .mps(3'd5),.link_width(N[4:0]),.pclk_rate(RATE[4:0]),.symbol_step(running),.tx_take(running),
        .pause_req(1'b0),.block_offset(offset),.tx_data,.tx_k,.rx_valid,.block_start,
        .os_boundary(1'b0),.rx_error(1'b0),.rx_data,.rx_k,.link_disable(1'b0),.feature_enable(ENABLE_DLF),
        .extended_sync(1'b0),.dl_active,.scaled,.tx_valid,.tx_ready,
        .tx_tlp({{2*T{1'b0}},submitted}),.tx_dwords(33'd1028),.rx_tlp_valid,.rx_tlp,.rx_dwords,
        .rx_ready,.aspm_reject(1'b0),.pm_valid(1'b0),.pm_type(8'd0),.block_tlp(1'b0),.ack_only(1'b0),
        .recovery_req,.outstanding,.bad_tlp,.bad_dllp,.fc_error,.overflow,.replay_timeout,
        .protocol_error,.malformed_tlp);
    always @(posedge clk) begin
        offset<=running ? offset+4 : 0;
        rx_valid<=running;
        rx_k<=tx_k;
        block_start<=offset==0;
        rx_data<=tx_data;
        if (rst_n && (bad_tlp || bad_dllp || fc_error || overflow || protocol_error ||
                      malformed_tlp || recovery_req || replay_timeout)) $fatal(1,"link error");
        if (tx_valid[0] && tx_ready[0]) begin
            if (!accepted && dut.lcrc!==32'h6e3e1a54) $fatal(1,"4 KiB LCRC %h",dut.lcrc);
            accepted++;
        end
        if (dut.accept) in_queue++;
        if (rx_tlp_valid[0] && rx_ready[0]) begin
            if (rx_dwords[10:0]!==1028 || rx_tlp[31:0]!==32'h00000060 ||
                address_of(rx_tlp[127:0])!==64'h1_00000000+4096*delivered)
                $fatal(1,"header %0d",delivered);
            for (int j=0;j<1024;j++)
                if (rx_tlp[128+32*j+:32]!==(32'h7824c000 ^ (delivered<<16) ^ j))
                    $fatal(1,"packet %0d DW%0d",delivered,j);
            delivered++; in_queue--;
        end
    end
    task automatic prepare(input int index);
        submitted[127:0]=request_header(MWR,64'h1_00000000+4096*index,
                                         0,16'h0100,0,0,1024,15,15);
        for (int j=0;j<1024;j++) submitted[128+32*j+:32]=32'h7824c000 ^ (index<<16) ^ j;
    endtask
    // Model the DL_Active pause through L1 and retraining. A full TLP
    // queued at L0 entry can occupy the wire for longer than a microsecond.
    task automatic resume;
        int age, launch;
        bit [1:0] seen;
        launch=-1;
        do @(negedge clk); while (dut.busy);
        stopped=1;
        repeat(8) @(negedge clk);
        prepare(9); tx_valid=1; stopped=0;
        do begin
            @(posedge clk);
            if (age*(64>>RATE)>4000 && !(&seen))
                $fatal(1,"L0 entry UpdateFC late, seen=%b cycle=%0d",seen,age);
            if (dut.fc_grant) begin
                logic [7:0] kind;
                kind=G<3 ? tx_data[15:8] : tx_data[23:16];
                if (G<3 ? !tx_k[0] || tx_data[7:0]!=8'h5c : tx_data[15:0]!=16'hacf0)
                    $fatal(1,"missing SDP at L0 entry");
                if (kind!=8'h80 && kind!=8'h90) $fatal(1,"wrong UpdateFC class");
                seen[kind[4]]=1;
            end
            if (tx_ready[0]) launch=age;
            age++;
            @(negedge clk);
            if (launch>=0) tx_valid=0;
        end while (!(&seen) || launch<0);
        wait(delivered==10 && !outstanding);
        $display("PASS Gen%0d x%0d L0 return: both UpdateFC classes within 1 us, 4 KiB TLP starts at cycle %0d",G,N,launch);
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wait(dl_active); @(negedge clk);
        if (scaled!==ENABLE_DLF) $fatal(1,"scale negotiation");
        tx_valid=1;
        for (int i=0;i<WINDOW;i++) begin
            prepare(i); do @(posedge clk); while (!tx_ready[0]); @(negedge clk);
        end
        prepare(WINDOW);
        wait(in_queue==WINDOW && !outstanding);
        repeat(12) @(negedge clk);
        if (accepted!=WINDOW || tx_ready[0]) $fatal(1,"exceeded credit limit");
        rx_ready=1; @(negedge clk); rx_ready=0;
        do @(posedge clk); while(!tx_ready[0]); @(negedge clk);
        rx_ready=1;
        for (int i=WINDOW+1;i<9;i++) begin
            prepare(i); do @(posedge clk); while (!tx_ready[0]); @(negedge clk);
        end
        tx_valid=0;
        wait(delivered==9 && !outstanding); @(negedge clk);
        if (in_queue || accepted!=9 || |rx_tlp_valid) $fatal(1,"queue residue");
        resume();
        $display("PASS maximum payload: LCRC, backpressure and refill, window=%0d",WINDOW);
        $finish;
    end
    initial #150000 $fatal(1,"timeout accepted=%0d in queue=%0d delivered=%0d",accepted,in_queue,delivered);
endmodule
