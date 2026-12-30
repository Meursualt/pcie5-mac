module tb_replay;
    import pcie_dl_pkg::*;
    bit clk, rst_n, link_up, in_l0, extended_sync, symbol_step;
    always #5 clk=!clk;
    bit [7:0] dllp_valid;
    bit [255:0] dllp;
    bit new_valid, grant, sent_tlp;
    bit [1183:0] new_tlp;
    bit [10:0] new_len;
    wire new_ready, valid, replaying, outstanding, protocol_error, timeout, retrain;
    wire [1183:0] packet;
    wire [10:0] dwords;
    wire [11:0] seq;
    wire [31:0] lcrc;
    pcie_replay #(.DEPTH(4), .ND(8)) tx(.*,.new_end(sent_tlp && grant));
    bit [2:0] rv, rc;
    bit [35:0] numbers;
    bit receiver_error, ack_grant;
    wire [2:0] accept;
    wire ack_valid, bad_tlp, duplicate;
    wire [31:0] ack_dllp;
    pcie_sequence_rx #(.NT(3)) rx(.clk,.rst_n,.merge_ack(1'b0),.link_up,.receiver_error,.ack_grant,
        .valid(rv),.corrupt(rc),.seq(numbers),.accept,.ack_valid,.bad_tlp,.duplicate,.ack_dllp);

    task automatic launch(input int n, input bit retry, input bit finish);
        grant=1; new_valid=1; sent_tlp=finish;
        new_tlp=96'h00100000_0f563412_01000000 + 96'(n<<8);
        if (n==12'habc) new_tlp=96'h00100000_0f563412_01000000;
        new_len=3;
        #1;
        if (!valid || seq!==n[11:0] || replaying!==retry || new_ready===retry ||
            packet!==new_tlp || dwords!==3) $fatal(1,"wrong transmission %0d (%0d)",n,seq);
        if (n==12'habc && lcrc!==32'h59a91fa1) $fatal(1,"LCRC %h",lcrc);
        @(negedge clk);
        grant=0; new_valid=0; sent_tlp=0;
    endtask
    task automatic respond(input logic nak, input logic [11:0] id);
        dllp_valid=1;
        dllp[31:0]={id[7:0],4'b0,id[11:8],8'b0,nak ? 8'h10 : 8'h00};
        @(negedge clk);
        dllp_valid=0;
    endtask
    task automatic receive_set(input logic [35:0] ids, input logic [2:0] mask, invalid, expected);
        numbers=ids; rv=mask; rc=invalid;
        #1;
        if (accept!==expected) $fatal(1,"accept %b expected %b",accept,expected);
        @(negedge clk);
        rv=0; rc=0;
    endtask
    initial begin
        repeat(2) @(negedge clk);
        rst_n=1; link_up=1; in_l0=1;
        respond(0,12'hfff);
        if (protocol_error) $fatal(1,"legal empty ACK");
        respond(0,2);
        if (!protocol_error) $fatal(1,"future ACK not rejected");
        for (int n=0;n<4;n++) launch(n,0,1);
        grant=1; new_valid=1;
        #1;
        if (new_ready) $fatal(1,"retry storage exceeded");
        grant=0; new_valid=0;
        respond(1,0);
        launch(1,1,1);
        respond(0,2);
        launch(3,1,1);
        respond(0,3);
        if (outstanding || replaying) $fatal(1,"retry not drained");
        for (int n=4;n<4095;n++) begin
            launch(n,0,1); respond(0,n);
        end
        launch(4095,0,1); launch(0,0,1); launch(1,0,1);
        // Eight receive slots, slot zero first. Cross both halves of
        // the reduction with masked, repeated and unrelated DLLPs.
        dllp={ack_packet(0,4095),ack_packet(1,1),ack_packet(0,4095),32'h80,
              ack_packet(0,4095),ack_packet(1,0),ack_packet(0,4094),ack_packet(1,4094)};
        dllp_valid=8'b10111011;
        @(negedge clk);
        if (replaying || protocol_error) $fatal(1,"new ACK did not supersede NAK");
        dllp={ack_packet(0,4095),32'h80,ack_packet(0,4095),32'h90,
              ack_packet(1,4095),32'h20,ack_packet(0,4095),32'h80};
        dllp_valid='1;
        @(negedge clk);
        dllp_valid=0;
        if (!replaying || protocol_error) $fatal(1,"duplicate ACK cancelled NAK");
        launch(0,1,1); launch(1,1,1);
        // Report a backwards and a future response. Neither suppresses
        // the legitimate cumulative ACK later in the same beat.
        dllp={ack_packet(0,1),32'h80,ack_packet(1,4095),ack_packet(0,0),
              32'h20,ack_packet(1,2),32'h90,ack_packet(0,0)};
        dllp_valid='1;
        @(negedge clk);
        dllp_valid=0;
        if (!protocol_error || replaying || outstanding) $fatal(1,"invalid response polluted the window");

        launch(2,0,0);
        respond(1,1);
        sent_tlp=1;
        @(negedge clk);
        sent_tlp=0; symbol_step=1;
        repeat(6800) @(negedge clk);
        if (timeout || retrain) $fatal(1,"timeout during pending replay");
        launch(2,1,1);
        repeat(3000) @(negedge clk);
        in_l0=0;
        repeat(5000) @(negedge clk);
        if (timeout || replaying) $fatal(1,"advanced in recovery");
        in_l0=1;
        repeat(3749) @(negedge clk);
        if (timeout) $fatal(1,"early timeout");
        @(negedge clk);
        if (!timeout || !replaying) $fatal(1,"missing 27000 symbol timeout");
        launch(2,1,1);
        respond(1,1); launch(2,1,1);
        respond(1,1);
        if (!retrain || !outstanding) $fatal(1,"retry counter rollover");
        in_l0=0;
        @(negedge clk);
        in_l0=1;
        launch(2,1,1);
        respond(0,2);
        if (outstanding) $fatal(1,"outstanding after cumulative ACK");

        for (int n=3;n<=6;n++) launch(n,0,1);
        respond(1,2); launch(3,1,1);
        respond(1,2); launch(4,1,1);
        respond(0,4); launch(5,1,1); launch(6,1,1);
        @(negedge clk);
        if (replaying || retrain) $fatal(1,"newer ACK did not suppress deferred NAK");
        respond(1,4); launch(5,1,1);
        respond(1,4); launch(6,1,1);
        @(negedge clk);
        if (!replaying) $fatal(1,"unresolved NAK was lost");
        launch(5,1,1); launch(6,1,1); respond(0,6);
        extended_sync=1; launch(7,0,1);
        repeat(22498) @(negedge clk);
        respond(0,6);
        if (timeout || replaying) $fatal(1,"early extended replay");
        @(negedge clk);
        if (!timeout || !replaying) $fatal(1,"duplicate ACK delayed timeout");
        launch(7,1,1); respond(0,7);

        receive_set({12'd2,12'd1,12'd0},7,0,7);
        if (!ack_valid || ack_dllp!==32'h02000000) $fatal(1,"cumulative ACK");
        ack_grant=1;
        receive_set(2,1,0,0);
        if (!duplicate || ack_dllp!==32'h02000000) $fatal(1,"duplicate");
        receive_set(4,1,0,0);
        if (!bad_tlp || !ack_valid || ack_dllp!==32'h02000010) $fatal(1,"out of order");
        receive_set(5,1,0,0);
        if (ack_valid || bad_tlp) $fatal(1,"duplicate NAK or gap report");
        receive_set(3,1,0,1);
        receive_set(4,1,1,0);
        if (!ack_valid || ack_dllp!==32'h03000010) $fatal(1,"bad LCRC");
        receive_set(4,1,0,1);
        for (int n=5;n<=4096;n++) receive_set(n[11:0],1,0,1);
        if (ack_dllp!==0) $fatal(1,"RX sequence wrap");
        link_up=0;
        @(negedge clk);
        if (outstanding || ack_valid || seq!=0) $fatal(1,"link loss");
        $display("PASS sequence and replay: 4096 wrap, eight DLLPs, ACK/NAK, replay timer, rollover and retrain");
        $finish;
    end
    initial #800000 $fatal(1,"replay timeout");
endmodule
