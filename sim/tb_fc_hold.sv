// DLLP silence from first L0 through feature exchange, FI1, FI2 and Active.
// x2 Gen1/2 W32 transfers one complete legacy DLLP per beat.
module tb_fc_hold;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    bit clk, rst_n, link_up, in_l0, tx_hold, fast, send;
    wire [2:0] tx_ready;
    localparam logic [127:0] WRITE=128'h12345678_00100000_0f001000_01000040;
    bit [63:0] rx_data;
    bit [7:0] rx_k;
    wire [7:0] tx_k;
    wire [63:0] tx_data;
    wire dl_up, dl_active, received_dllp, recovery_req, bad_dllp;
    wire fc_error, framing_error, replay_timeout, replay_rollover, protocol_error;
    always #5 clk=!clk;
    pcie_dl #(.LANES(2)) dut(
        .clk,.rst_n,.link_up,.in_l0,.tx_hold,.capture_data(in_l0),
        .gen(fast ? 3'd2 : 3'd1),.mps(3'd0),.link_width(5'd2),.pclk_rate(5'(fast)),
        .symbol_step(in_l0),.tx_take(in_l0),.pause_req(1'b0),.block_offset(4'd0),
        .tx_k,.tx_data,.rx_valid(in_l0),.block_start(1'b0),.os_boundary(1'b0),
        .rx_error(1'b0),.rx_data,.rx_k,.link_disable(1'b0),.feature_enable(1'b1),
        .extended_sync(fast),.tx_valid({2'b0,send}),.tx_tlp(3552'(WRITE)),.tx_dwords(33'd4),.tx_ready,
        .rx_ready(3'b111),.aspm_reject(1'b0),.pm_valid(1'b0),.block_tlp(1'b0),
        .ack_only(1'b0),.pm_type(8'd0),.dl_up,.dl_active,.received_dllp,.recovery_req,
        .bad_dllp,.fc_error,.framing_error,.replay_timeout,.replay_rollover,.protocol_error);

    task automatic beat(input bit expire=0);
        @(posedge clk);
        if (recovery_req!==expire || {fc_error,framing_error,replay_timeout,replay_rollover,protocol_error}!==0)
            $fatal(1,"%0t expected Recovery=%b, got %b",$time,expire,recovery_req);
        if (tx_hold && {tx_k,tx_data}!==0) $fatal(1,"transmitted during DLLP hold");
        @(negedge clk);
    endtask
    task automatic receive_packet(input logic [31:0] p, input bit corrupt=0);
        rx_data={END_K,dllp_crc(p)^16'(corrupt),p,SDP}; rx_k=8'h81;
        beat();
        rx_data=0; rx_k=0;
        if ({received_dllp,bad_dllp}!=={!corrupt,corrupt}) $fatal(1,"DLLP decode %h",p);
        beat(corrupt); // The bad frame is timed to land on the deadline.
    endtask
    task automatic timeout_after(input int clocks);
        repeat(clocks-1) beat();
        beat(1);
        in_l0=0; beat();
    endtask
    initial begin
        repeat(2) @(negedge clk);
        rst_n=1; link_up=1; tx_hold=1; beat();
        in_l0=1;
        timeout_after(15000);
        in_l0=1;
        repeat(14998) beat();
        receive_packet(32'h01000002);
        tx_hold=0; #1;
        if (tx_data[39:8]!==32'h01008002 || dl_up) $fatal(1,"feature ACK after hold");
        repeat(14998) beat();
        receive_packet(32'h01008002,1);
        in_l0=0; beat();
        $display("PASS blocked L0 and discovery, valid/bad Feature on 240 us deadline");

        in_l0=1;
        receive_packet(fc_packet(FC1,POSTED,0,0,0,0));
        receive_packet(fc_packet(FC1,NONPOSTED,0,0,0,0));
        timeout_after(15000);
        in_l0=1;
        receive_packet(fc_packet(FC1,COMPLETION,0,0,0,0));
        repeat(15001) beat();
        if (!dl_up || dl_active) $fatal(1,"expected FI2");
        receive_packet(fc_packet(FC2,POSTED,0,0,0,0));
        repeat(15001) beat();
        if (!dl_active) $fatal(1,"expected Active");
        $display("PASS incomplete FI1 expires, all infinite disables timeout in FI2 and Active");

        in_l0=0; link_up=0; beat();
        link_up=1; beat(); in_l0=1;
        for (int i=0;i<3;i++) receive_packet(fc_packet(FC1,2'(i),12'(i==0),0,0,0));
        if (!dl_up || dl_active) $fatal(1,"finite FI2");
        repeat(14999) beat();
        in_l0=0; beat(); fast=1; beat();
        in_l0=1;
        timeout_after(30000);
        in_l0=1;
        receive_packet(fc_packet(FC2,POSTED,1,0,0,0));
        if (!dl_active) $fatal(1,"finite Active");
        repeat(29998) beat();
        receive_packet(ack_packet(0,12'hfff));
        timeout_after(30000);
        if (!dl_active) $fatal(1,"Recovery lost DL state");
        $display("PASS finite FI2, 62.5 to 125 MHz across L0 exit, Active ACK on deadline");
        // Drain the wake updates before pausing TX without leaving L0.
        in_l0=1; receive_packet(ack_packet(0,12'hfff));
        if (dut.flow.due!==0) $fatal(1,"updates still pending");
        tx_hold=1; send=1;
        begin
            logic [18:0] saved;
            saved=dut.flow.timer;
            for (int i=1;i<=30000;i++) begin
                beat(i==30000);
                if (dut.flow.timer!==saved || dut.flow.due!==3 || dut.fc_valid!==0 || tx_ready!==0)
                    $fatal(1,"Active hold at clock %0d timer=%d due=%b valid=%b",i,dut.flow.timer,dut.flow.due,dut.fc_valid);
            end
        end
        tx_hold=0;
        for (int i=0;i<2;i++) begin
            logic [31:0] p;
            p=fc_packet(UPDATE,2'(i),8,i==0 ? 64 : 8,0,0);
            #1;
            if ({tx_k,tx_data}!=={8'h81,END_K,dllp_crc(p),p,SDP} || tx_ready!==0)
                $fatal(1,"expected UpdateFC %h before write, got %h",p,tx_data);
            beat();
        end
        #1;
        if (tx_ready!==1 || tx_data[7:0]!==STP || !tx_k[0]) $fatal(1,"missing queued write");
        beat(); send=0; repeat(2) beat();
        $display("PASS Active hold, RX expires at 30000 clocks, TX frozen, P and NP before write");
        $finish;
    end
endmodule
