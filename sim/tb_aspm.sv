// A Root Port without ASPM receives PM_Active_State_Request_L1 on
// the line. Exercise rejection, repetition, priority and a stalled TX.
module tb_aspm #(parameter int G=5);
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int T=1184, RATE=G==1 ? 0 : 4;
    localparam int GAP=(38000+(64>>RATE)-1)/(64>>RATE);
    bit clk, rst_n, external_rx, in_l0, take, turn_off, read_req, completion;
    bit [3:0] offset;
    bit [511:0] incoming;
    bit [63:0] keys;
    wire [511:0] tx_data;
    wire [63:0] tx_k;
    wire [2:0] tx_ready;
    wire dl_up, dl_active, outstanding, have_fc, block_tlp, pm_valid, ack_only;
    wire rx_pm_l1, rx_pm_l23, rx_pm_ack, rx_pm_aspm, aspm_reject, enter_sleep, enter_l2;
    wire [7:0] pm_type;
    wire send_msg, turn_off_seen, turn_off_ack;
    wire [127:0] msg;
    wire [127:0] rd=request_header(MRD,0,0,16'h2913,0,1,1,15,0);
    wire [95:0] cpl=completion_header(rd[63:0],16'h2913,UR,0,4,0);
    wire [4:0] pclk_rate=RATE;
    int sent;
    always #5 clk=!clk;
    always @(posedge clk) offset<=rst_n ? offset+4 : 0;
    pcie_dl #(.LANES(16),.RX_DEPTH(2)) dl(
        .clk,.rst_n,.link_up(rst_n),.in_l0,.tx_hold(1'b0),.capture_data(rst_n),.gen(3'(G)),.mps(3'd0),
        .link_width(5'd16),.pclk_rate,.symbol_step(in_l0),.tx_take(take),.pause_req(1'b0),
        .block_offset(offset),.tx_data,.tx_k,.rx_valid(in_l0),.block_start(offset==0),
        .os_boundary(1'b0),.rx_error(1'b0),.rx_data(external_rx ? incoming : tx_data),
        .rx_k(external_rx ? keys : tx_k),.link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),.dl_up,.dl_active,
        .tx_valid({completion,read_req,send_msg}),.tx_tlp({T'(cpl),T'(rd),T'(msg)}),
        .tx_dwords({11'd3,11'd3,11'd4}),.tx_ready,.rx_ready(3'd7),
        .pm_valid,.pm_type,.block_tlp,.ack_only,.aspm_reject,.rx_pm_l1,.rx_pm_l23,
        .rx_pm_ack,.rx_pm_aspm,.outstanding,.have_fc);
    pcie_pm #(.ROOT_PORT(1)) pm(
        .clk,.rst_n,.tick_us(1'b0),.dl_active,.in_l0,.d3hot(1'b0),.turn_off_seen,.turn_off_ack,
        .outstanding,.transactions_pending(1'b0),.tl_pending(send_msg || read_req),.have_fc,
        .rx_pm_l1,.rx_pm_l23,.rx_pm_ack,.rx_pm_aspm,.got_eios(1'b0),.idle_reached(1'b0),
        .pclk_rate,.reply_ready(tx_ready[0]),.aspm_reject,.block_tlp,.pm_valid,.ack_only,
        .enter_sleep,.enter_l2,.pm_type);
    pcie_messages #(.ROOT_PORT(1)) messages(
        .clk,.rst_n,.dl_up,.bdf(16'h2913),.old_post(1'b0),.message_valid(1'b0),.message(160'd0),
        .report(3'd0),.turn_off,.quiescent(!outstanding),.aspm_reject,.turn_off_seen,
        .turn_off_ack,.valid(send_msg),.ready(tx_ready[0]),.packet(msg));
    task automatic inject(input logic [31:0] p);
        // Interleave reserved encodings before and after the real DLLP.
        for (int i=0;i<4;i++) begin
            logic [31:0] d;
            d=i==1+p[0] ? p : i==0 ? 32'h22 : 32'h25+i;
            // One SDP per Symbol Time. Fill lanes 8 to 15 with PAD or IDL.
            incoming[128*i+:128]=G==1 ? {{8{8'hf7}},8'hfd,dllp_crc(d),d,8'h5c} :
                                         {64'b0,dllp_crc(d),d,SDP_TOKEN};
        end
        keys=G==1 ? {4{16'hff81}} : 0;
        @(negedge clk); incoming=0; keys=0;
    endtask
    always @(posedge clk) if (rst_n) begin
        if (dl.bad_dllp || dl.framing_error || dl.protocol_error || dl.replay_timeout || enter_sleep)
            $fatal(1,"link error or accepted ASPM");
        if (|tx_ready) begin
            logic [127:0] h;
            h=tx_data[(G==1 ? 24 : 32)+:128];
            case (sent)
                0,2: if (h!==128'h00000000_00000000_14001329_00000034 || tx_ready!=1)
                         $fatal(1,"missing NAK or wrong header %h",h);
                1: if (h!==128'h00000000_00000000_19001329_00000033) $fatal(1,"lost turn off");
                3: if (tx_ready!=2 || h[95:0]!==rd[95:0]) $fatal(1,"lost read");
                4: if (tx_ready!=4 || h[95:0]!==cpl) $fatal(1,"lost Completion");
                default: $fatal(1,"duplicate response");
            endcase
            sent++;
        end
    end
    initial begin
        repeat(3) @(negedge clk); rst_n=1; take=1; in_l0=1;
        wait(dl_active); @(negedge clk); external_rx=1; take=0; turn_off=1;
        inject(PM_ASPM); turn_off=0;
        repeat(3) begin
            if (!aspm_reject || !send_msg || |tx_ready || pm_valid) $fatal(1,"NAK backpressure");
            @(negedge clk);
        end
        take=1; @(negedge clk);
        inject(ack_packet(0,0)); repeat(3) @(negedge clk);
        if (sent!=2) $fatal(1,"turn off not released");
        inject(ack_packet(0,1)); inject(PM_ASPM);
        if (aspm_reject) $fatal(1,"repeated request");
        @(negedge clk); in_l0=0; repeat(50) @(negedge clk); in_l0=1;
        repeat(GAP-3) @(negedge clk); inject(PM_ASPM);
        if (aspm_reject) $fatal(1,"gap counted Recovery");
        repeat(GAP-1) @(negedge clk); inject(PM_ASPM); read_req=1; completion=1;
        if (!aspm_reject) $fatal(1,"missing new request");
        // First NAK and PME_Turn_Off consumed both Posted headers.
        repeat(5) begin
            #1;
            if (dl.credit_ok!==6 || |tx_ready || !aspm_reject) $fatal(1,"bypassed stalled NAK");
            @(negedge clk);
        end
        inject(fc_packet(UPDATE,POSTED,3,16,0,0));
        wait(tx_ready[1]); @(posedge clk); @(negedge clk); read_req=0;
        wait(tx_ready[2]); @(posedge clk); @(negedge clk); completion=0;
        if (sent!=5) $fatal(1,"NAK did not precede delayed TLPs");
        inject(ack_packet(0,4)); inject(PM_ACK);
        if (!rx_pm_ack || rx_pm_aspm || rx_pm_l1 || rx_pm_l23) $fatal(1,"PM Ack masked");
        inject(PM_L23);
        if (!rx_pm_l23 || rx_pm_l1 || !block_tlp) $fatal(1,"PM L23 masked");
        inject(PM_L1);
        if (!rx_pm_l1 || !enter_l2) $fatal(1,"lost first entry type");
        $display("PASS Gen%0d Root PM: reserved DLLPs, ASPM NAK, blocked TX, 9.5 us gap, priority",G);
        $finish;
    end
    initial #250000 $fatal(1,"PM response timeout, sent %0d",sent);
endmodule
