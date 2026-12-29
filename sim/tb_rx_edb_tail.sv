// Gen1, W32. A shortened SKP moves COM to byte 2 or 3 of the next
// word. The last data word retires just as the EIOS tail arrives.
module tb_rx_edb_tail;
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    bit clk, rst_n, rx_valid, gap;
    always #8 clk=!clk;
    bit [5:0] state;
    bit [31:0] rx_data;
    bit [3:0] rx_k;
    bit [2:0] rx_status;
    wire os_valid, stream_valid, rx_error, lane_error, buffer_fault;
    wire [3:0] os_kind, stream_k;
    wire [31:0] stream_data;
    pcie_phy_rx #(.LANES(1),.PIPE_WIDTH(32)) dut(
        .clk,.rst_n,.state,.gen(3'd1),.disable_scramble(1'b1),.precode(1'b0),
        .check_pattern(1'b0),.seed_index(3'b0),.rx_valid,.rx_data_valid(rx_valid && !gap),
        .rx_data,.rx_k,.rx_start_block(1'b0),.rx_header(2'b0),.rx_status,.buffer_fault,.lane_error,
        .active(1'b1),.link_width(5'd1),.lane_base(4'b0),.reversed(1'b0),.clear_runs(1'b0),
        .capture_data(1'b1),.framing_error(1'b0),.os_valid,.os_kind,.stream_valid,.stream_k,.stream_data,.rx_error);

    task automatic beat(input bit [31:0] data, input bit [3:0] k=0,
                        input bit [2:0] status=0, expected=0);
        rx_data=data; rx_k=k; rx_status=status;
        @(posedge clk);
        if ({lane_error,rx_error,buffer_fault}!==expected)
            $fatal(1,"data %h k %b RxStatus %b faults %b expected %b",
                data,k,status,{lane_error,rx_error,buffer_fault},expected);
        @(negedge clk);
    endtask

    localparam logic [127:0] TS={{10{TS2_ID}},8'd0,8'd2,8'd32,8'd0,8'd0,COM};
    // Substitute an EDB before COM, inside the ordered set, or after it.
    task automatic trial(input int offset, input bit [3:0] edb, input bit [2:0] status,
                         input bit [2:0] expected, input bit prefix=0, bare=0);
        bit [31:0] data, last;
        bit [3:0] k;
        rx_valid=0;
        repeat(2) @(negedge clk);
        state=RC_CONFIG;
        rx_valid=1;
        for (int i=0;i<4;i++) beat(TS[32*i+:32],4'(i==0));
        state=RC_IDLE;
        repeat(2) beat(0);
        state=L0;
        case (offset)
            1: begin
                beat({SKP,SKP,SKP,COM},15);
                beat({24'h332211,SKP},1);
                data={IDL,IDL,COM,8'h44}; k=14;
            end
            2: begin beat({16'h2211,SKP,COM},3); data={IDL,COM,16'h4433}; k=12; end
            3: begin beat({8'h11,SKP,SKP,COM},7); data={COM,24'h443322}; k=8; end
        endcase
        if (prefix) begin data[7:0]=EDB; k[0]=1; end
        beat(data,k,prefix ? 4 : bare ? 2 : 0,prefix ? 3'b100 : 0);
        last=bare ? {IDL,IDL,IDL,COM} : offset==1 ? 0 : offset==2 ? {16'h8080,IDL,IDL} : {8'h80,IDL,IDL,IDL};
        for (int j=0;j<4;j++) if (edb[j]) last[8*j+:8]=EDB;
        if (!stream_valid || stream_data!==(prefix ? 32'h44002211 : 32'h44332211) ||
            stream_k!==(prefix ? 4'b0100 : 0)) $fatal(1,"prefix lost %b %h",stream_k,stream_data);
        if (offset==1) begin
            if (!os_valid || os_kind!==OS_EIOS) $fatal(1,"late EIOS");
            gap=1; repeat(3) beat({4{EDB}},15,4); gap=0;
        end
        beat(last,(bare ? 4'hf : offset==1 ? 4'h0 : offset==2 ? 4'h3 : 4'h7)|edb,status,expected);
        if (os_valid!==(offset!=1) || os_kind!==OS_EIOS || stream_valid) $fatal(1,"missing or repeated EIOS");
        for (int n=4;n<8;n++) beat({4{EDB}},15,3'(n));
    endtask

    initial begin
        repeat(2) @(negedge clk); rst_n=1;
        trial(1,4'b0001,4,6);     // the fourth symbol is on the next valid beat
        trial(1,4'b0011,4,6);
        trial(1,0,4,6);           // status without a byte location
        trial(1,0,7,6);
        trial(1,0,5,7);
        trial(1,0,6,7);
        trial(1,4'b0010,4,0);     // D00 followed by a tail-only EDB
        trial(3,4'b1000,4,6,0,1); // bare COM before COM IDL IDL EDB (PIPE p119)
        trial(2,4'b0100,4,0);
        trial(2,4'b1100,4,0); // two located errors, both past the boundary
        trial(3,4'b1000,4,0);
        trial(3,4'b0010,4,6); // damaged second IDL
        trial(3,4'b0100,4,6); // damaged third IDL
        trial(2,4'b0010,4,6); // corrupt fourth EIOS symbol
        trial(2,4'b1001,4,6); // error in EIOS and another in the tail
        trial(2,0,0,0,1);     // affected data keeps its position
        trial(2,0,4,6);       // no byte location
        trial(2,4'b0100,7,6);
        trial(2,4'b0100,5,7);
        trial(2,4'b0100,6,7);
        // A COM from before loss of symbol lock cannot cover this EDB.
        rx_valid=0; beat(0);
        rx_valid=1; beat({COM,24'b0},8);
        rx_valid=0; beat(0);
        rx_valid=1; beat({EDB,IDL,IDL,IDL},15,4,6);
        $display("PASS Gen1 W32 EIOS offsets 1/2/3, EDB before, inside and after, status 100/111/101/110");
        $finish;
    end
endmodule
