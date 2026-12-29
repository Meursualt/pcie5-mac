// Base 5.0 4.2.6.2.3 and 7.5.3.19. A Root Port can access its
// local Link Control 2 while TS2 transmission is still in progress.
module tb_poll_margin #(parameter int G=5);
    import pcie_pkg::*;
    localparam logic [15:0] DEEMPH=G>1 ? 16'h0040 : 0;
    bit clk, rst_n, write;
    bit [5:0] state;
    bit [3:0] be;
    bit [31:0] wdata;
    wire [31:0] rdata;
    wire [2:0] tx_margin;
    always #5 clk=!clk;
    pcie_config #(.ROOT_PORT(1),.LANES(1),.MAX_GEN(G)) cfg(
        .clk,.rst_n,.state,.hot_reset(1'b0),.write,.addr(12'h090),.be,.wdata,.rdata,
        .gen(3'd1),.eq_status(12'd0),.eq_event(3'd0),.retimers(2'd0),.tx_margin);

    task automatic program_link(input logic [15:0] value, input logic [3:0] bytes);
        wdata={16'b0,value}; be=bytes; write=1;
        @(negedge clk); write=0;
    endtask
    task automatic check_link(input logic [15:0] value);
        if (rdata[15:0]!==value || tx_margin!==value[9:7])
            $fatal(1,"Gen%0d state=%0d Link Control 2=%h expected=%h margin=%d",
                   G,state,rdata[15:0],value,tx_margin);
    endtask
    initial begin
        repeat(2) @(negedge clk);
        rst_n=1;
        check_link(DEEMPH | 16'(G));
        @(posedge clk); state<=POLL_ACTIVE;
        @(negedge clk);
        program_link(16'h03a1,3);
        check_link(DEEMPH | 16'h03a1);
        // The LTSSM enters Polling.Configuration on the write edge.
        // Only the margin clears. Keep CSR write asserted across entry.
        wdata=32'h0d81; be=3; write=1;
        @(posedge clk); state<=POLL_CONFIG;
        @(negedge clk);
        check_link(DEEMPH | 16'h0c01);
        // First full cycle: bit 7 takes the write, bits 9:8 stay clear.
        program_link(16'h00a1,1);
        check_link(DEEMPH | 16'h0ca1);
        // The next two writes each preserve the other byte.
        program_link(16'h0200,2);
        check_link(DEEMPH | 16'h02a1);
        program_link(16'h0081,1);
        repeat(4) @(negedge clk);
        check_link(DEEMPH | 16'h0281);
        @(posedge clk); state<=CFG_WIDTH_START;
        @(negedge clk);
        check_link(DEEMPH | 16'h0281);
        $display("PASS RP Gen%0d Polling.Configuration concurrent write, first cycle and byte preservation",G);
        $finish;
    end
endmodule
