// Base 5.0 4.2.13.2. Both roles use this checker before SDS.
module tb_ctl_tail #(parameter int W=32, parameter bit ROOT=1);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    bit clk, rst_n, reversed, step, first, removed;
    bit [2:0] gen;
    bit [2*W-1:0] pins;
    wire [1:0] os_valid, lane_error, margin_valid;
    wire [7:0] os_kind, os_tail;
    wire [29:0] margin;
    wire rx_error;
    wire [31:0] status;
    bit [1:0] clear;
    always #5 clk=!clk;

    pcie_phy_rx #(.LANES(2),.PIPE_WIDTH(W)) rx(
        .clk,.rst_n,.state(pcie_pkg::RC_IDLE),.gen,.disable_scramble(1'b0),.precode(1'b0),
        .check_pattern(1'b0),.seed_index(reversed ? 6'o01 : 6'o10),.rx_valid({2{rst_n}}),
        .rx_data_valid({2{step}}),.rx_start_block({2{first}}),.rx_header({2{pcie_pkg::HDR_OS}}),
        .rx_status({2{1'b0,removed,1'b0}}),.rx_data(pins),.rx_k((W/4)'(0)),
        .active(2'b11),.link_width(5'd2),.lane_base(4'd0),.reversed,
        .clear_runs(1'b0),.capture_data(1'b1),.framing_error(1'b0),
        .os_valid,.os_kind,.os_tail,.margin,.margin_valid,.lane_error,.rx_error);

    pcie_config #(.LANES(2),.ROOT_PORT(ROOT)) cfg(
        .clk,.rst_n,.hot_reset(1'b0),.state(pcie_pkg::RC_IDLE),.gen,.lane_error,
        .addr(12'h128),.rdata(status),.write(|clear),.be(4'b1),.wdata(32'(clear)));

    // Logical Lane 0 has a single bad identifier in a shortened Standard
    // SKP. Its next block header reveals the incomplete set. Lane 1 is clean.
    task automatic send_dw(input logic [31:0] a,b, input bit head, bare=0);
        for (int j=0;j<32;j+=W) begin
            step=1; first=head && j==0; removed=bare && first;
            pins=reversed ? {a[j+:W],b[j+:W]} : {b[j+:W],a[j+:W]};
            @(negedge clk);
            if (rx_error || ((!bare || j+W<32) && |lane_error))
                $fatal(1,"unexpected fault before SDS");
        end
    endtask

    localparam logic [31:0] GOOD=32'h9c381978; // No Command
    initial begin
        for (int g=4;g<=5;g++) for (int pin=0;pin<2;pin++) for (int fault=0;fault<3;fault++) begin
            logic [1:0] bad;
            logic [31:0] prefix, flip;
            gen=3'(g); reversed=1'(pin); rst_n=0; step=0; clear=0;
            repeat(2) @(negedge clk); rst_n=1;
            prefix={4{skp_id(gen)}};
            send_dw(prefix^1,prefix,1);
            send_dw(32'hbcbf9de1,32'hbb0786e1,0);
            // Two flipped CRC bits preserve even parity. Bit 23 is Margin Parity.
            flip=fault==1 ? 32'h300 : fault==2 ? 32'h800000 : 0;
            send_dw(GOOD^flip,GOOD,1,1);
            bad=fault!=0 ? 2'b01<<pin : 0;
            if (os_valid!==3 || os_kind[4*(1-pin)+:4]!==OS_CTL ||
                os_kind[4*pin+:4]!==(W==32 ? OS_BAD : OS_CTL) ||
                os_tail[4*pin+:4]!==(W==32 ? OS_CTL : OS_DATA) ||
                margin!=={2{8'h9c,7'h38}} || margin_valid!==~bad || lane_error!==bad)
                $fatal(1,"Gen%0d W%0d pin%0d fault%0d kind=%h tail=%h valid=%b lane=%b",
                       g,W,pin,fault,os_kind,os_tail,margin_valid,lane_error);
            step=0; first=0; removed=0; @(negedge clk);
            if ({lane_error,margin_valid,rx_error}!==0 || status!==32'(bad))
                $fatal(1,"repeated event or wrong Lane Error Status %h",status);
            clear=2'b10>>pin; @(negedge clk);
            if (status!==32'(bad)) $fatal(1,"cleared the wrong lane");
            clear=2'b01<<pin; @(negedge clk);
            if (status!==0) $fatal(1,"Lane Error Status not cleared");
        end
        $display("PASS Gen4/5 x2 W%0d ROOT=%b Control SKP CRC, parity and Lane Error Status",W,ROOT);
        $finish;
    end
endmodule
