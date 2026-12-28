// A Control SKP on a reversed x4 link carries three independent parity
// values. Inject a different fault on each physical lane.
module lane_events #(parameter int W=32) (input logic clk, output logic done);
    import pcie_pkg::*;
    bit rst_n, hot_reset, write;
    bit [11:0] addr;
    bit [31:0] wdata;
    bit [2:0] gen=5;
    bit [4*W-1:0] rx_data;
    bit [3:0] valid, first;
    bit [7:0] header;
    wire [3:0] lane_error, parity_error, first_parity_error, second_parity_error;
    wire [31:0] rdata;
    wire rx_error;
    pcie_phy_rx #(.LANES(4),.PIPE_WIDTH(W)) rx(
        .clk,.rst_n,.gen,.state(pcie_pkg::L0),.disable_scramble(1'b0),.precode(1'b0),
        .check_pattern(1'b0),.seed_index(12'h053),.rx_valid(4'hf),.rx_data_valid(valid),
        .rx_start_block(first),.rx_elec_idle(4'b0),.rx_header(header),.rx_status(12'b0),
        .rx_data,.rx_k({W/2{1'b0}}),.active(4'hf),.link_width(5'd4),.lane_base(4'd0),
        .reversed(1'b1),.clear_runs(1'b0),.capture_data(1'b1),.framing_error(1'b0),
        .lane_error,.parity_error,.first_parity_error,.second_parity_error,.rx_error);
    pcie_config #(.LANES(4)) cfg(.clk,.rst_n,.hot_reset,.addr,.write,.be(4'hf),.wdata,
        .state(pcie_pkg::L0),.gen,.dl_active(1'b1),.dl_up(1'b1),.link_up(1'b1),.link_width(5'd4),
        .eq_event(3'd0),.enhanced_rx(2'd0),.bw_event(2'd0),.gen2_deemphasis(1'b0),
        .lane_error,.parity_error,.first_parity_error,.second_parity_error,.rdata);
    int receive_errors;
    always @(posedge clk)
        if (!rst_n) receive_errors<=0;
        else if (rx_error) receive_errors<=receive_errors+1;
    task automatic send(input logic [1:0] hdr, input logic [511:0] payload, input bit cut_lane0=0);
        header={4{hdr}};
        for (int j=0;j<128/W;j++) begin
            first=j==0 ? 15 : 0;
            for (int i=0;i<4;i++) rx_data[W*i+:W]=payload[128*i+W*j+:W];
            valid=cut_lane0 && j>=13 ? 14 : 15;
            @(negedge clk); valid=0; first=0;
            if (j==2 || j==12) @(negedge clk);
        end
    endtask
    task automatic check(input logic [11:0] off, input int value);
        addr=off; #1;
        if (rdata!==value) $fatal(1,"W%0d reg %h got %h expected %h",W,addr,rdata,value);
    endtask
    task automatic truncated_skp(input logic [2:0] rate, input bit odd);
        logic [127:0] control;
        gen=rate;
        control={rate==3 ? 32'h000000e1 : 32'h9c381978,{12{skp_id(gen)}}};
        rst_n=0; @(negedge clk); rst_n=1;
        // At W8 the SKP end marker and parity arrive on different
        // beats. Pin 0 loses the last three symbols before block realignment.
        send(HDR_OS,{4{control}},1);
        send(HDR_OS,{4{exit_pattern(gen)}});
        check(12'h128,1);
        @(negedge clk); write=1; wdata=1; @(negedge clk); write=0;
        send(HDR_OS,{4{sds_pattern(gen)}});
        send(HDR_DATA,{4{127'b0,odd}});
        control[111:109]={odd,{2{rate>=4 && odd}}};
        send(HDR_OS,{4{control}});
        @(negedge clk);
        if (receive_errors!=1) $fatal(1,"truncated SKP errors %0d",receive_errors);
        check(12'h128,0);
        check(12'h170,0); check(12'h174,0); check(12'h178,0);
        @(negedge clk);
        // Within the same block, the gap after the marker must preserve
        // a real parity check. Flip only pin 0's local parity.
        send(HDR_DATA,{4{127'b0,odd}});
        send(HDR_OS,{{3{control}},control^(128'b1<<111)});
        @(negedge clk);
        if (receive_errors!=1) $fatal(1,"parity forced recovery");
        check(rate==3 ? 12'h128 : 12'h170,1);
        check(12'h174,0); check(12'h178,0);
        @(negedge clk);
    endtask
    initial begin
        done=0;
        repeat(3) @(negedge clk); rst_n=1;
        send(HDR_OS,{4{128'h8787878787878787_87878787878787e1}});
        send(HDR_DATA,{4{128'd1}});
        send(HDR_OS,{32'h9c38f878,{12{8'h99}},32'h9c38d978,{12{8'h99}},
                     32'h9c38b978,{12{8'h99}},32'h9c387978,{12{8'h99}}});
        @(negedge clk);
        hot_reset=1; @(negedge clk); hot_reset=0;
        check(12'h170,1); check(12'h174,2); check(12'h178,4); check(12'h128,8);
        @(negedge clk); write=1; addr=12'h174; wdata=2; @(negedge clk); write=0;
        check(12'h170,1); check(12'h174,0); check(12'h178,4);
        @(negedge clk); gen=3;
        send(HDR_OS,{4{128'h5555555555555555_55555555555555e1}});
        send(HDR_DATA,{4{128'd1}});
        send(HDR_OS,{{3{32'h000080e1,{12{8'haa}}}},32'h000000e1,{12{8'haa}}});
        @(negedge clk);
        check(12'h128,9); check(12'h174,0); check(12'h178,4);
        if (receive_errors) $fatal(1,"parity forced recovery");
        @(negedge clk); rst_n=0; @(negedge clk);
        check(12'h128,0); check(12'h170,0); check(12'h178,0);
        if (W==8) begin
            for (int g=3;g<=5;g++) begin
                truncated_skp(3'(g),0);
                truncated_skp(3'(g),1);
            end
            $display("PASS truncated SKP on pin 0, even and odd Gen3/4/5 data");
        end
        done=1;
    end
endmodule
module tb_lane_status;
    bit clk;
    always #5 clk=!clk;
    wire [2:0] done;
    for (genvar i=0;i<3;i++) lane_events #(8<<i) instance_i(clk,done[i]);
    initial begin
        wait(&done);
        $display("PASS lane status: reversed x4, two retimers, Gen3/5 parity, margin CRC, RW1CS, 8/16/32");
        $finish;
    end
    initial #10000 $fatal(1,"lane status timeout");
endmodule
