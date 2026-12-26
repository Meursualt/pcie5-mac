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
    always @(posedge clk) if (rst_n && rx_error) $fatal(1,"parity forced recovery");
    task automatic send(input logic [1:0] hdr, input logic [511:0] payload);
        header={4{hdr}};
        for (int j=0;j<128/W;j++) begin
            first=j==0 ? 15 : 0;
            for (int i=0;i<4;i++) rx_data[W*i+:W]=payload[128*i+W*j+:W];
            valid=15; @(negedge clk); valid=0; first=0;
            if (j==2) @(negedge clk);
        end
    endtask
    task automatic check(input logic [11:0] off, input int value);
        addr=off; #1;
        if (rdata!==value) $fatal(1,"W%0d reg %h got %h expected %h",W,addr,rdata,value);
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
        @(negedge clk); rst_n=0; @(negedge clk);
        check(12'h128,0); check(12'h170,0); check(12'h178,0);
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
    initial #5000 $fatal(1,"lane status timeout");
endmodule
