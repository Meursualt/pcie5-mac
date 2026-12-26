// A partner drives a live Link through Recovery into Configuration
// twice. Higher-numbered physical lanes acquire new logical numbers.
module tb_rewidth #(parameter bit FOREIGN=0);
    import pcie_pkg::*;
    bit clk, rst_n, recovery_req, autonomous;
    bit [3:0] candidates=15;
    wire [5:0] state;
    wire [3:0] request, tx_enable, active;
    wire [4:0] link_width;
    wire [31:0] lane_id;
    wire [11:0] seed_index;
    wire [1:0] bw_event;
    wire detect, link_up, in_l0;
    wire polling=state==POLL_ACTIVE || state==POLL_CONFIG;
    wire resize=state==RC_CONFIG;
    wire offers=state==CFG_WIDTH_START || state==CFG_WIDTH_ACCEPT;
    wire second=state==POLL_CONFIG || state==CFG_COMPLETE;
    wire [3:0] participants=offers ? candidates : request==OS_DATA ? 0 : active;
    wire [319:0] last_ts;
    wire [15:0] runs;
    bit [1:0] beat;
    bit [1:0] events;
    bit connected;
    wire finished=|tx_enable && (beat==3 || request==OS_DATA);
    always #5 clk=!clk;
    for (genvar i=0;i<4;i++) begin : peer
        wire [7:0] number=FOREIGN && state==RC_LOCK ? 8'(i+32) : lane_id[8*i+:8];
        assign last_ts[80*i+:80]={40'd0,1'b0,autonomous,5'b11111,1'b0,8'd32,number,8'b0,COM};
        assign runs[4*i+:4]=participants[i] ? 8 : 0;
    end
    always @(posedge clk) begin
        beat<=!tx_enable || finished ? 0 : beat+1'b1;
        if (in_l0) connected<=1;
        if (connected && !link_up && !(FOREIGN && state==DET_QUIET)) $fatal(1,"LinkUp dropped");
        if (|bw_event) begin
            if (events) $fatal(1,"repeated change");
            events<=bw_event;
        end
    end
    pcie_ltssm #(.LANES(4),.ROOT_PORT(1)) dut(
        .clk,.rst_n,.enable(1'b1),.target_speed(3'd1),.retrain(1'b0),.link_disable(1'b0),
        .hot_reset(1'b0),.dl_active(link_up),.recovery_req,.received_dllp(1'b0),
        .disable_bypass(1'b1),.auto_speed_disable(1'b0),.extended_sync(1'b0),
        .force_eq(1'b0),.select_deemphasis(1'b0),.enter_compliance(1'b0),
        .modified_compliance(1'b0),.compliance_sos(1'b0),.compliance_preset(4'd0),
        .tx_margin(3'd0),.loop_end(4'd0),.enter_sleep(1'b0),.enter_l2(1'b0),
        .wake_link(1'b0),.pclk_rate(5'd0),.gen(3'd1),.pipe_ready(1'b1),
        .detect_done(detect),.detected(4'hf),.rx_elec_idle(4'd0),.rx_valid(4'hf),
        .os_valid(participants),.inverted(4'd0),.ts2({4{second}}),
        .link_pad({4{polling || resize}}),.lane_pad({4{polling || resize || offers}}),
        .os_tail(16'b0),.os_kind({4{second ? pcie_pkg::OS_TS2 : pcie_pkg::OS_TS1}}),.run(runs),.idles(16'h8888),
        .last_ts,.finished,.stream_paused(1'b1),.packet_start(1'b1),.sent(request),
        .eq_accepted(4'hf),.setting_error(4'd0),.state,.detect,.tx_enable,
        .request,.link_up,.in_l0,.active,.link_width,.lane_id,.seed_index,.bw_event);

    task automatic narrow(input logic [3:0] proposal, mask, input bit automatic_change);
        logic [3:0] previous;
        previous=active; candidates=proposal; events=0;
        autonomous=automatic_change; recovery_req=1; @(negedge clk); recovery_req=0;
        wait(state==CFG_WIDTH_START); @(negedge clk);
        if (tx_enable!==previous) $fatal(1,"reactivated excluded lanes");
        wait(in_l0); @(negedge clk);
        if (active!==mask || link_width!=$countones(mask) || tx_enable!==mask ||
            lane_id[31:24]!==8'(link_width-1) || seed_index!==12'o3210 ||
            events!==(automatic_change ? 2 : 1))
            $fatal(1,"active %b width %0d ids %h seeds %o cause %b",active,link_width,lane_id,seed_index,events);
        repeat(16) begin
            @(negedge clk);
            if (!in_l0 || active!==mask) $fatal(1,"lost negotiated width");
        end
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wait(in_l0); @(negedge clk);
        if (events || active!=15 || seed_index!=12'o3210) $fatal(1,"initial x4");
        if (FOREIGN) begin
            recovery_req=1; @(negedge clk); recovery_req=0;
            wait(state==RC_LOCK); @(negedge clk);
            repeat(1500000) begin
                if (state!=RC_LOCK || !link_up) $fatal(1,"early exit %d",state);
                @(negedge clk);
            end
            @(negedge clk);
            if (state!=DET_QUIET || link_up || |events) $fatal(1,"accepted unrelated lanes");
            $display("PASS foreign lane numbers discarded after 24 ms without a bandwidth event");
            $finish;
        end
        narrow(4'b1100,4'b1100,1);
        narrow(4'b1011,4'b1000,0);
        $display("PASS x4 to x2 to x1 without DL loss, original seeds, inactive lanes and bandwidth reasons");
        $finish;
    end
    initial #16000000 $fatal(1,"width change timeout state %0d",state);
endmodule
