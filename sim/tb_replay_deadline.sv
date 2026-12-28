// One packet is outstanding. The last eligible timer beat can carry a
// NAK for the previous sequence, a duplicate ACK, or an invalid NAK.
module tb_replay_deadline #(parameter int PIPE_WIDTH=32);
    import pcie_dl_pkg::*;
    bit clk, rst_n, extended_sync, new_valid;
    bit [1:0] dllp_valid;
    bit [63:0] dllp;
    wire valid, new_ready, replaying, outstanding, protocol_error, timeout, retrain;
    wire [11:0] seq;
    wire [1183:0] packet;
    localparam logic [1183:0] TLP=96'h00100000_0f563412_01000000;
    always #5 clk=!clk;
    pcie_replay #(.DEPTH(2),.ND(2),.PIPE_WIDTH(PIPE_WIDTH)) dut(
        .clk,.rst_n,.link_up(rst_n),.in_l0(rst_n),.symbol_step(rst_n),.extended_sync,
        .dllp_valid,.dllp,.new_valid,.new_tlp(TLP),.new_len(11'd3),.new_ready,
        .grant(valid),.sent_tlp(valid),.new_end(valid),.valid,.packet,.seq,
        .replaying,.outstanding,.protocol_error,.timeout,.retrain);

    task automatic deadline(input logic [11:0] n, input bit nak, invalid);
        logic [11:0] previous;
        previous=n-1'b1;
        new_valid=1;
        #1;
        if (!new_ready || seq!==n) $fatal(1,"new TLP %h",n);
        @(negedge clk); new_valid=0;
        repeat((extended_sync ? 90000 : 27000)/(PIPE_WIDTH/8)-1) @(negedge clk);
        if (replaying || timeout || !outstanding) $fatal(1,"early replay");
        dllp_valid=3;
        dllp={ack_packet(0,previous),ack_packet(nak,invalid ? n+12'd1 : previous)};
        @(negedge clk); dllp_valid=0;
        #1;
        if (!valid || !replaying || seq!==n || packet!==TLP || retrain ||
            timeout!==(!nak || invalid) || protocol_error!==invalid)
            $fatal(1,"seq=%h NAK=%b invalid=%b replay=%b timeout=%b protocol_error=%b",
                   n,nak,invalid,replaying,timeout,protocol_error);
        @(negedge clk);
        if (timeout || protocol_error || replaying || !outstanding) $fatal(1,"retry tail");
        dllp_valid=1; dllp=ack_packet(0,n);
        @(negedge clk); dllp_valid=0;
        if (outstanding) $fatal(1,"retry did not retire");
    endtask
    initial begin
        repeat(2) @(negedge clk); rst_n=1;
        deadline(0,1,0);
        deadline(1,0,0);
        deadline(2,1,1);
        extended_sync=1;
        deadline(3,1,0);
        $display("PASS W%0d replay deadline: NAK at FFF and extended limit, duplicate ACK, invalid NAK",PIPE_WIDTH);
        $finish;
    end
endmodule
