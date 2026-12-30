// Gen1 x1. A 1280-byte MWr starts four ST before a SKP deadline
// and crosses two deadlines. The PHY delivers COM COM on W16 and
// COM SKP COM on W32. Follow with Logical Idle and a one-DW MWr.
module tb_skp_prefix #(parameter int W=32, IDLE_DW=1);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int B=W/8, TRAIN=8*16, GAP=16, LONG=GAP+1276;
    localparam int PAIR=LONG+1280+20, SPAN=W==16 ? 2 : 3;
    localparam int SHORT=PAIR+4*IDLE_DW, BYTES=SHORT+24;
    // K.STP excludes training within four symbols. Idle can require
    // the first two TS identifiers. Deskew registers one more beat.
    localparam int LIMIT=(IDLE_DW==0 ? 4 : 8)/B+1;
    bit clk, rst_n;
    always #(2*B) clk=!clk;
    bit [5:0] state;
    bit [W-1:0] rx_data;
    bit [B-1:0] rx_k;
    bit [2:0] rx_status;
    wire [W-1:0] stream_data;
    wire [B-1:0] stream_k;
    wire [3:0] os_kind, os_tail;
    wire stream_valid, os_valid, lane_error, rx_error;
    pcie_phy_rx #(.LANES(1),.PIPE_WIDTH(W)) rx(
        .clk,.rst_n,.state,.gen(3'd1),.disable_scramble(1'b0),.precode(1'b0),
        .check_pattern(1'b0),.seed_index(3'd0),.rx_valid(rst_n),.rx_data_valid(rst_n),
        .rx_data,.rx_k,.rx_start_block(1'b0),.rx_header(2'b0),.rx_status,.lane_error,
        .active(1'b1),.link_width(5'd1),.lane_base(4'b0),.reversed(1'b0),.clear_runs(1'b0),
        .capture_data(rst_n),.framing_error(1'b0),.os_valid,.os_kind,.os_tail,
        .stream_valid,.stream_k,.stream_data,.rx_error);

    bit [8:0] plain[BYTES+32];
    task automatic write_packet(input int at, words, input bit number);
        bit [95:0] header;
        bit [31:0] crc;
        header=96'(request_header(MWR,64'h2000,0,16'h0100,0,0,11'(words),15,words==1 ? 0 : 15));
        plain[at]={1'b1,STP};
        plain[at+2]=9'(number);
        for (int j=0;j<12;j++) plain[at+3+j]={1'b0,header[8*j+:8]};
        for (int j=0;j<4*words;j++) plain[at+15+j]={1'b0,8'(17*j+3)};
        crc='1;
        for (int j=1;j<15+4*words;j++) crc=crc_byte(crc,plain[at+j][7:0]);
        for (int j=0;j<4;j++) plain[at+15+4*words+j]={1'b0,~crc[8*j+:8]};
        plain[at+19+4*words]={1'b1,END_K};
    endtask

    int cycle, sets, received, pin_end, delay;
    always @(posedge clk) if (rst_n) begin
        cycle++;
        if ({rx_error,lane_error}!==0) $fatal(1,"PHY error at %0d",cycle);
        if (os_valid) begin
            if (sets>=9 || {os_kind,os_tail}!==(sets<8 ? {OS_TS2,OS_DATA} : {OS_SKP,OS_SKP}))
                $fatal(1,"unexpected set %0d kind %h tail %h",sets,os_kind,os_tail);
            sets++;
        end
        for (int j=0;j<B;j++)
            if (rx_k[j] && rx_data[8*j+:8]==END_K) pin_end=cycle;
        if (stream_valid) for (int j=0;j<B;j++) begin
            if ({stream_k[j],stream_data[8*j+:8]}!==plain[received])
                $fatal(1,"symbol %0d expected %h got %h",received,plain[received],
                       {stream_k[j],stream_data[8*j+:8]});
            received++;
            // Both packets end at a deskew word boundary. The W32
            // input END is in slot 2, with its output END in slot 3.
            if (received==BYTES) delay=cycle-pin_end;
        end
    end

    initial begin
        bit [127:0] ts;
        bit [15:0] q;
        bit [8:0] sym;
        int n;
        write_packet(LONG,320,0);
        write_packet(SHORT,1,1);
        ts={{10{TS2_ID}},8'h00,8'h02,8'd32,8'd0,8'd0,COM};
        repeat(3) @(negedge clk);
        rst_n=1;
        for (int t=-TRAIN;t<BYTES+32;t+=B) begin
            state=t<0 ? RC_CONFIG : t<GAP ? RC_IDLE : L0;
            rx_status=t==PAIR ? 3'b010 : 3'b000;
            for (int j=0;j<B;j++) begin
                n=t+j;
                if (n<0) sym={n%16==0,ts[8*((TRAIN+n)%16)+:8]};
                else if (n<PAIR) sym=plain[n];
                else if (n<PAIR+SPAN) sym={1'b1,n==PAIR || n==PAIR+SPAN-1 ? COM : SKP};
                else sym=plain[n-SPAN];
                // Independent serial scrambler. COM resets, SKP holds,
                // and all other symbols advance even when sent clear.
                if (sym=={1'b1,COM}) q='1;
                else if (sym!={1'b1,SKP}) for (int k=0;k<8;k++) begin
                    if (n>=0 && !sym[8]) sym[k]^=q[15];
                    q={q[14:0],1'b0} ^ (q[15] ? 16'h0039 : 16'h0000);
                end
                {rx_k[j],rx_data[8*j+:8]}=sym;
            end
            @(negedge clk);
        end
        if (sets!=9 || received<BYTES || delay<1 || delay>LIMIT)
            $fatal(1,"sets=%0d bytes=%0d END delay=%0d limit=%0d beats",sets,received,delay,LIMIT);
        $display("PASS Gen1 x1 W%0d Idle=%0d DW END delay=%0d limit=%0d beats",W,IDLE_DW,delay,LIMIT);
        $finish;
    end
endmodule
