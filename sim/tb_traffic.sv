// Three packets can end in one x16 beat. Dropping one must not alter
// the data or Posted ordering dependencies of its two neighbours.
module tb_traffic;
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit clk, rst_n;
    bit [2:0] accept, ready;
    bit [3*T-1:0] packets;
    bit [32:0] sizes;
    wire [2:0] valid;
    wire [3*T-1:0] data;
    wire overflow, malformed_tlp;
    always #5 clk=!clk;
    pcie_rx_queues #(.NT(3),.DEPTH(4),.CPL_DEPTH(4)) queue(
        .clk,.rst_n,.link_up(rst_n),.accept,.packets,.sizes,.valid,.ready,.data,.overflow,.malformed_tlp);
    task automatic offer(input int invalid_slot);
        logic [127:0] wr,rd;
        logic [95:0] cpl;
        wr=request_header(MWR,32'h120,0,16'h100,0,0,1,15,0);
        wr[127:96]=32'h12345678;
        rd=request_header(MRD,32'h140,0,16'h100,0,8'h42,1,15,0);
        {rd[15],rd[11]}=2'b11;
        cpl=completion_header(rd[63:0],16'h200,UR,0,4,0);
        packets={T'(cpl),T'(rd),T'(wr)}; sizes={11'd3,11'd3,11'd4};
        packets[T*invalid_slot+12+:3]=3'd7;
        accept=7; #1;
        if (!malformed_tlp || overflow) $fatal(1,"TC classification");
        @(negedge clk); accept=0;
        if (invalid_slot==0) begin
            if (valid!==6) $fatal(1,"dropped Posted packet still blocks");
        end else begin
            if (valid!==1 || data[127:0]!==wr) $fatal(1,"Posted order or data");
            ready=1; @(negedge clk); ready=0;
            if (valid!==(invalid_slot==1 ? 4 : 2)) $fatal(1,"queue release %b",valid);
        end
        if ((valid[1] && data[T+:96]!==rd[95:0]) || (valid[2] && data[2*T+:96]!==cpl))
            $fatal(1,"TC0 packet or 10-bit Tag damaged");
        ready=7; @(negedge clk); ready=0;
        if (valid || malformed_tlp) $fatal(1,"phantom packet");
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        for (int i=0;i<3;i++) offer(i);
        $display("PASS mixed TC queue: invalid P, NP or Cpl discarded, TC0 order and 10-bit tags preserved");
        $finish;
    end
endmodule
