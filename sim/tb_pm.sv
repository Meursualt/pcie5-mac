module tb_pm;
    import pcie_dl_pkg::*;
    bit clk, rst_n, dl_active, in_l0, d3hot, have_fc;
    bit tl_pending, turn_off_seen, turn_off_ack, interrupted;
    bit [1:0] outstanding;
    wire [1:0] hold, send, only_ack, sleep_request, l2, reject;
    wire [7:0] packet[2];
    bit eios, idle_reached;
    always #5 clk=!clk;
    for (genvar p=0;p<2;p++) begin : side
        wire received=send[1-p] && !interrupted;
        pcie_pm #(.ROOT_PORT(p==0)) dut(.clk,.rst_n,.tick_us(1'b1),.dl_active,.in_l0,
            .d3hot(d3hot && p==1),.turn_off_seen,.turn_off_ack,.tl_pending,.have_fc,
            .outstanding(outstanding[p]),.transactions_pending(1'b0),
            .rx_pm_l1(received && packet[1-p]==PM_L1),.rx_pm_l23(received && packet[1-p]==PM_L23),
            .rx_pm_ack(received && packet[1-p]==PM_ACK),.rx_pm_aspm(p==1 && in_l0),
            .aspm_reject(reject[p]),
            .pclk_rate(5'd0),.reply_ready(1'b0),
            .got_eios(eios),.idle_reached,.block_tlp(hold[p]),.pm_valid(send[p]),.ack_only(only_ack[p]),
            .enter_sleep(sleep_request[p]),.enter_l2(l2[p]),.pm_type(packet[p]));
    end
    task automatic advance;
        @(negedge clk);
    endtask
    initial begin
        repeat(2) advance();
        rst_n=1; dl_active=1; in_l0=1; d3hot=1; outstanding=3;
        repeat(5) advance();
        if (|hold || |send || |reject) $fatal(1,"credit gate or wrong role ASPM response");
        have_fc=1; tl_pending=1; advance();
        if (|hold) $fatal(1,"blocked PMCSR completion");
        tl_pending=0; repeat(4) advance();
        if (hold!=2 || send!=0) $fatal(1,"EP drain");
        in_l0=0; repeat(3) advance(); in_l0=1; advance();
        if (hold!=2 || send!=0) $fatal(1,"lost drain on Recovery");
        outstanding[1]=0; advance();
        if (send!=2 || packet[1]!=PM_L1 || hold!=3) $fatal(1,"enter L1");
        repeat(4) advance();
        if (hold!=3 || send!=2) $fatal(1,"RP drain");
        tl_pending=1; interrupted=1; in_l0=0; repeat(3) advance();
        if (|send || |hold) $fatal(1,"interrupted negotiation");
        interrupted=0; in_l0=1; #1;
        if (hold!=2 || send!=0) $fatal(1,"pending TLP escaped on exit from Recovery");
        advance();
        if (send!=2 || hold!=3) $fatal(1,"L1 restart");
        tl_pending=0; advance();
        if (send!=2 || hold!=3) $fatal(1,"root must drain after restart");
        outstanding[0]=0; advance();
        if (only_ack!=1 || packet[0]!=PM_ACK || sleep_request!=2) $fatal(1,"PM Ack");
        repeat(3) advance();
        if (send!=1 || sleep_request!=2) $fatal(1,"waiting for EIOS");
        // Lose the peer's EIOS after receiving PM_Request_Ack.
        in_l0=0; tl_pending=1; repeat(5) advance(); in_l0=1; advance();
        if (send!=2 || hold!=3 || packet[1]!=PM_L1) $fatal(1,"no restart after missing EIOS");
        repeat(3) advance();
        if (sleep_request!=2 || send!=1) $fatal(1,"second PM Ack");
        eios=1; advance();
        if (sleep_request!=3 || send!=0 || |l2) $fatal(1,"L1 commit");
        in_l0=0; eios=0; repeat(2) advance();
        idle_reached=1; advance(); idle_reached=0; in_l0=1; advance();
        if (|hold || |send) $fatal(1,"blocked TLP after successful L1");
        d3hot=0; tl_pending=0; turn_off_seen=1; repeat(3) advance();
        if (|send) $fatal(1,"no TO Ack yet");
        turn_off_ack=1; repeat(2) advance();
        if (packet[1]!=PM_L23 || !send[1]) $fatal(1,"L23 request");
        in_l0=0; repeat(4) advance(); in_l0=1; advance();
        if (packet[1]!=PM_L23 || send!=2 || hold!=3) $fatal(1,"L23 restart");
        repeat(2) advance();
        if (l2!=3 || sleep_request!=2 || only_ack!=1) $fatal(1,"L23 handshake");
        eios=1; advance();
        if (sleep_request!=3) $fatal(1,"L23 commit");
        $display("PASS PCI-PM: credit and retry drain, Recovery interruption, L1 and L2/L3 Ready");
        $finish;
    end
endmodule
