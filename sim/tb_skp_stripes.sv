// Gen2 x16 W32. The second shortened SKP loses its final SKP on TARGET, or on all lanes with ALL_SHORT.
// MIXED puts ACK and MWr in one stripe. Lane 0 then looks like a TS
// with K.SDP in place of Link Number, followed by a valid TS suffix.
module tb_skp_stripes #(parameter bit TS_TWO=0, DLLP=0, REVERSE=0, FULL_RATE=0,
                        parameter int SKEW=0, parameter bit MIXED=0, ALL_SHORT=0);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    localparam int GAP=16, START=16+GAP, OFF=GAP*16, ROWS=40;
    localparam int TARGET=MIXED ? 0 : 15, WR=OFF+(MIXED ? 8 : 0);
    localparam int BYTES=OFF+ROWS*16, SYMBOLS=START+4+ROWS;
    localparam int DELAY=SKEW<0 ? -SKEW : SKEW, R=FULL_RATE ? 1 : 2;
    bit clk, rst_n, observe, rx_valid;
    bit [15:0] step;
    always #(4/R) clk=!clk;
    bit [5:0] state;
    bit [47:0] rx_status;
    bit [511:0] rx_data;
    bit [63:0] rx_k;
    wire [15:0] lane_error, os_valid;
    wire [63:0] os_kind, os_tail, stream_k;
    wire [511:0] stream_data;
    wire stream_valid, rx_error;
    pcie_phy_rx #(.LANES(16),.PIPE_WIDTH(32)) rx(
        .clk,.rst_n,.state,.gen(3'd2),.disable_scramble(1'b0),.precode(1'b0),
        .check_pattern(1'b0),.seed_index(48'b0),.rx_valid({16{rx_valid}}),.rx_data_valid(step),
        .rx_data,.rx_k,.rx_start_block(16'b0),.rx_header(32'b0),.rx_status,.lane_error,
        .active(16'hffff),.link_width(5'd16),.lane_base(4'b0),.reversed(REVERSE),.clear_runs(1'b0),
        .capture_data(observe),.framing_error(1'b0),.os_valid,.os_kind,.os_tail,
        .stream_valid,.stream_k,.stream_data,.rx_error);

    bit [8:0] expected[BYTES];
    bit [15:0] trained;
    int skipped[16];
    int received;
    always @(posedge clk) if (observe) begin
        if ({rx_error,lane_error}!==17'b0) $fatal(1,"receiver error, lanes %h",lane_error);
        for (int i=0;i<16;i++) if (os_valid[i]) begin
            if (os_kind[i*4+:4]!== (trained[i] ? OS_SKP : OS_TS2) ||
                (os_tail[i*4+:4]!==OS_DATA && (!trained[i] || os_tail[i*4+:4]!==OS_SKP)))
                $fatal(1,"lane %0d unexpected ordered set %h/%h",i,os_kind,os_tail);
            trained[i]<=1;
            skipped[i]+=int'(os_kind[i*4+:4]==OS_SKP)+int'(os_tail[i*4+:4]==OS_SKP);
        end
        if (stream_valid) begin
            if (received>=BYTES) $fatal(1,"extra stream beat");
            for (int j=0;j<64;j++)
                if ({stream_k[j],stream_data[8*j+:8]}!==expected[received+j])
                    $fatal(1,"byte %0d lane %0d expected %h got %h",received+j,j%16,
                           expected[received+j],{stream_k[j],stream_data[8*j+:8]});
            received<=received+64;
        end
    end

    function automatic bit [127:0] training(input bit [7:0] lane, id);
        return {{10{id}},8'd0,8'd6,8'd32,lane,8'd0,COM};
    endfunction

    initial begin
        bit [127:0] ts, mimic, second;
        bit [95:0] header;
        bit [63:0] ack;
        bit [31:0] crc;
        bit [15:0] q;
        bit [7:0] mask[ROWS+1], d;
        bit [8:0] sym;
        int n, row, t, pin;
        // Serial x^16+x^5+x^4+x^3+1, restarted at each COM. SKP holds.
        q='1;
        for (int j=0;j<=ROWS;j++) begin
            d=0;
            for (int k=0;k<8;k++) begin
                d[k]=q[15];
                q={q[14:0],1'b0} ^ (q[15] ? 16'h0039 : 16'b0);
            end
            mask[j]=d;
        end
        mimic=training(8'(TARGET),TS_TWO ? TS2_ID : TS1_ID);
        if (MIXED) mimic[15:8]=SDP;
        if (DLLP || MIXED) begin
            // ACK sequence 0 ends on lane 7.
            ack={END_K,pcie_dl_pkg::dllp_crc(32'b0),32'b0,SDP};
            for (int j=0;j<8;j++) expected[OFF+j]={j==0 || j==7,ack[j*8+:8]};
            if (!MIXED) for (int j=8;j<16;j++) expected[OFF+j]={1'b1,PAD};
        end
        if (!DLLP || MIXED) begin
            // Seq 0, 3DW MWr, both BEs full, address 0x2000. With STP
            // on lane 8, RID 01:02.7 puts 17h on lane 0 in stripe 1.
            // Mask 17h makes the raw byte 00h (Lane Number).
            expected[WR]={1'b1,STP};
            header=96'h00200000_ff000001_40000040;
            if (MIXED) header[47:40]=8'h17;
            for (int j=0;j<12;j++) expected[WR+3+j]={1'b0,header[j*8+:8]};
            for (int j=15;j<271;j++) expected[WR+j]={1'b0,8'(17*j+3)};
            for (int j=MIXED ? 2 : 0;j<15;j++)
                expected[OFF+TARGET+j*16]={1'b0,mimic[8*(j+1)+:8]^mask[j]};
            if (MIXED && ALL_SHORT) begin
                // Lane zero must wait for STP on lane eight. Keep lane
                // fifteen waiting for SDP on lane zero in that same row.
                second=training(8'd15,TS_TWO ? TS1_ID : TS2_ID);
                second[15:8]=header[39:32]^mask[0];
                for (int j=1;j<15;j++)
                    expected[OFF+15+j*16]={1'b0,second[8*(j+1)+:8]^mask[j]};
            end
            crc='1;
            for (int j=1;j<271;j++) begin
                d=expected[WR+j][7:0];
                for (int k=0;k<8;k++) crc=(crc>>1)^((crc[0]^d[k]) ? 32'hedb88320 : 32'b0);
            end
            for (int j=0;j<4;j++) expected[WR+271+j]={1'b0,~crc[8*j+:8]};
            expected[WR+275]={1'b1,END_K};
            for (int j=WR+276;j<OFF+288;j++) expected[j]={1'b1,PAD};
        end

        repeat(3) @(negedge clk);
        rst_n=1; observe=1; rx_valid=1;
        // Positive skew delays logical lane 0, negative delays the companion.
        for (int cyc=0;cyc<SYMBOLS/4*R+DELAY;cyc++) begin
            state=cyc<4*R ? RC_CONFIG : cyc<START/4*R ? RC_IDLE : L0;
            step=0; rx_status=0;
            for (int i=0;i<16;i++) begin
                pin=REVERSE ? 15-i : i;
                t=cyc-(i==(SKEW<0 ? (MIXED ? 8 : 15) : 0) ? DELAY : 0);
                if (t<0 || t>=SYMBOLS/4*R || t%R!=0) continue;
                t=t/R*4;
                step[pin]=1;
                if ((ALL_SHORT || i==TARGET) && t==START) rx_status[3*pin+:3]=3'b010;
                ts=training(8'(i),TS2_ID);
                for (int j=0;j<4;j++) begin
                    n=t+j;
                    row=n-START-(ALL_SHORT || i==TARGET ? 3 : 4);
                    if (n<16) sym={n==0,ts[8*n+:8]};
                    else if (n<START) sym={1'b0,mask[n-1]};
                    else if (row<0) sym={1'b1,n%2==0 ? COM : SKP};
                    else begin
                        // The shorter lane supplies one extra trailing Idle.
                        sym=row==ROWS ? 9'd0 : expected[OFF+16*row+i];
                        if (!sym[8]) sym[7:0]=sym[7:0]^mask[row];
                    end
                    if ((!DLLP || MIXED) && i==TARGET && row>=-1 && row<15 &&
                        sym!=={row==-1 || (MIXED && row==0),mimic[8*(row+1)+:8]})
                        $fatal(1,"TS image mismatch at symbol %0d",row+1);
                    if (MIXED && ALL_SHORT && i==15 && row>=-1 && row<15 &&
                        sym!=={row==-1,second[8*(row+1)+:8]})
                        $fatal(1,"second TS image mismatch at symbol %0d",row+1);
                    {rx_k[pin*4+j],rx_data[32*pin+8*j+:8]}=sym;
                end
            end
            @(negedge clk);
        end
        step=0; rx_valid=0;
        repeat(22) @(negedge clk);
        if (received!=BYTES || trained!='1) $fatal(1,"received %0d bytes TS2 %h",received,trained);
        for (int i=0;i<16;i++) if (skipped[i]!=2) $fatal(1,"lane %0d SKPs %0d",i,skipped[i]);
        $display("PASS Gen2 x16 W32 MIXED=%b ALL_SHORT=%b TS_TWO=%b DLLP=%b reverse=%b skew=%0d rate=%0d",MIXED,ALL_SHORT,TS_TWO,DLLP,REVERSE,SKEW,125*R);
        $finish;
    end
endmodule
