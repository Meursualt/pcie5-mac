// A local deletion can leave only COM before a received EIOS.
// The first bad IDL may look like the start of another ordered set.
module tb_skp_idle #(parameter int G=1, W=32);
    timeunit 1ps;
    timeprecision 1ps;
    import pcie_pkg::*;
    localparam int B=W/8, R=G==1 ? B : 1;
    bit clk, rst_n, rx_valid, rx_data_valid;
    always #(G==2 ? 1000*B : 2000) clk=!clk;
    bit [W-1:0] rx_data;
    bit [B-1:0] rx_k;
    bit [2:0] rx_status;
    wire os_valid, rx_error, lane_error, stream_valid;
    wire [3:0] os_kind, os_tail;
    pcie_phy_rx #(.LANES(1),.PIPE_WIDTH(W)) dut(
        .clk,.rst_n,.state(pcie_pkg::PM_WAIT),.gen(3'(G)),.disable_scramble(1'b1),
        .precode(1'b0),.check_pattern(1'b0),.seed_index(3'd0),.rx_valid,.rx_data_valid,
        .rx_data,.rx_k,.rx_status,.rx_start_block(1'b0),.rx_header(2'b0),
        .active(1'b1),.link_width(5'd1),.lane_base(4'b0),.reversed(1'b0),.clear_runs(1'b0),
        .capture_data(1'b0),.framing_error(1'b0),.os_valid,.os_kind,.os_tail,
        .stream_valid,.rx_error,.lane_error);

    int pos, received, tests;
    bit fault, pair;
    always @(posedge clk) if (rst_n) begin
        if (stream_valid || rx_error || lane_error) $fatal(1,"spurious receive error");
        if (os_valid) begin
            if (os_kind==OS_EIOS) received++;
            if (os_tail==OS_EIOS) received++;
            if (os_kind==OS_BAD || os_tail==OS_BAD) fault=1;
            if (os_kind==OS_EIOS && os_tail==OS_EIOS) pair=1;
        end
    end
    task automatic put(input logic [7:0] sym, input bit k);
        rx_data[8*pos+:8]=sym; rx_k[pos]=k; pos++;
        if (pos==B) begin
            rx_data_valid=1; pos=0; @(negedge clk);
            rx_data_valid=0; rx_status=0;
            repeat(R-1) @(negedge clk);
        end
    endtask
    // Variant 0 is intact. The others replace one IDL with another
    // control symbol or a data byte carrying the same value as IDL.
    task automatic eios(input int fault);
        put(COM,1);
        for (int j=0;j<3;j++) begin
            if (!fault || (fault-1)/5!=j) put(IDL,1);
            else case ((fault-1)%5)
                0: put(COM,1);
                1: put(SKP,1);
                2: put(FTS,1);
                3: put(SDP,1);
                4: put(IDL,0);
            endcase
        end
    endtask
    task automatic trial(input int lead, n, first, second);
        received=0; fault=0; pair=0;
        rx_valid=1;
        repeat(lead) put(0,0);
        rx_status=2; put(COM,1); repeat(n) put(SKP,1);
        if (first<0) begin
            // Data in place of COM, or only one of three IDLs marked K.
            put(COM,first!=-4);
            for (int i=1;i<=3;i++) put(IDL,first==-4 || i==-first);
        end else begin
            eios(first);
            if (G==2) eios(second);
        end
        while (pos!=0) put(0,0);
        rx_valid=0;
        repeat(12) @(negedge clk);
        if (first<0 ? received!=0 : (received!=G || fault))
            $fatal(1,"Gen%0d W%0d lead%0d SKP%0d variants %0d/%0d received%0d fault%0d",
                   G,W,lead,n,first,second,received,fault);
        // A late first match at byte 0 and an early second at byte 3.
        if (G==2 && B==4 && (lead+n)%4==0 && first>=1 && first<=10 &&
            (second==0 || second>10) && !pair)
            $fatal(1,"missing simultaneous EIOS events");
        tests++;
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1; @(negedge clk);
        for (int lead=0;lead<B;lead++) for (int n=0;n<5;n++)
            for (int a=-4;a<=15;a++)
                for (int b=0;b<=(G==2 && a>=0 ? 15 : 0);b++)
                    trial(lead,n,a,b);
        $display("PASS Gen%0d W%0d EIOS after %0d shortened SKP cases",G,W,tests);
        $finish;
    end
endmodule
