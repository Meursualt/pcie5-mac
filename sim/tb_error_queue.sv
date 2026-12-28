// A continuing stream of one error class must leave room for older
// reports of other severities (Base 5.0 section 6.2.3.2).
module tb_error_queue;
    import pcie_tlp_pkg::*;
    bit clk, rst_n, dl_up, ready;
    bit [2:0] report;
    wire valid;
    wire [127:0] packet;
    always #5 clk=!clk;
    pcie_messages ep(.clk,.rst_n,.dl_up,.bdf(16'h4200),.report,.ready,.valid,.packet,
        .message_valid(1'b0),.old_post(1'b0),.message(160'b0),.turn_off(1'b0),
        .quiescent(1'b1),.aspm_reject(1'b0));

    task automatic offer(input logic [2:0] events);
        ready=0; report=events; @(negedge clk); report=0;
    endtask
    task automatic take(input logic [7:0] code, input logic [2:0] more);
        ready=1; report=more; #1;
        if (!valid || packet!==message_header(16'h4200,0,code))
            $fatal(1,"expected error %h, valid %b packet %h",code,valid,packet);
        @(negedge clk); ready=0; report=0;
    endtask
    initial begin
        repeat(2) @(negedge clk); rst_n=1; dl_up=1;
        // Replenish every severity at each grant, including with TX stalls.
        offer(7);
        repeat(3) begin
            take(8'h33,7);
            offer(7);
            take(8'h31,7);
            take(8'h30,7);
        end
        take(8'h33,0);
        take(8'h31,0);
        take(8'h30,0);
        if (valid) $fatal(1,"failed to drain all severities");
        offer(7);
        take(8'h33,4);
        offer(4);
        take(8'h31,4);
        offer(4);
        take(8'h30,4);
        take(8'h33,0);
        if (valid) $fatal(1,"repeated fatal reports failed to merge");
        offer(3);
        take(8'h31,2);
        take(8'h30,2);
        take(8'h31,0);
        if (valid) $fatal(1,"duplicate report");
        offer(7);
        take(8'h33,4);
        dl_up=0; @(negedge clk); dl_up=1; #1;
        if (valid) $fatal(1,"old report after DL_Down");
        offer(4);
        take(8'h33,0);
        $display("PASS EP error queue: repeated fatal/nonfatal, stalled TX, coalescing and DL_Down");
        $finish;
    end
endmodule
