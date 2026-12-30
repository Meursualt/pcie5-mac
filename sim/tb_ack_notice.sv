// Gen1 x1. Reserve four symbols before the valid beat carrying K.END.
module tb_ack_notice #(parameter int W=32);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int B=W/8, T=8*(4096+20);
    bit clk, rst_n, valid;
    bit [W-1:0] data;
    bit [B-1:0] data_k;
    bit [11:0] number=12'h4f0;
    wire near_end, tlp_valid, bad_tlp, framing_error, interrupted_tlp, bad_dllp, dllp_valid;
    wire [11:0] seq;
    wire [10:0] dwords;
    wire [T-1:0] tlp;
    always #(W/4) clk=!clk;
    pcie_rx_framer #(.LANES(1),.PIPE_WIDTH(W),.MAX_PAYLOAD(4096)) dut(
        .clk,.rst_n,.legacy(1'b1),.clear(1'b0),.link_width(5'd1),.block_start(1'b0),
        .os_boundary(1'b0),.valid,.data,.data_k,.near_end,.tlp_valid,.tlp,.seq,.dwords,
        .bad_tlp,.framing_error,.interrupted_tlp,.bad_dllp,.dllp_valid);

    task automatic beat(input bit enable, notice, done, corrupt);
        valid=enable;
        @(posedge clk);
        if (near_end!==notice)
            $fatal(1,"seq %h valid %b near_end %b expected %b",number,valid,near_end,notice);
        @(negedge clk);
        if ({tlp_valid,bad_tlp}!=={done,done && corrupt} ||
            {framing_error,interrupted_tlp,bad_dllp,dllp_valid}!==4'b0)
            $fatal(1,"seq %h delivery or integrity error",number);
    endtask

    task automatic packet(input int phase, words, input bit wide, td, gaps, corrupt=0);
        bit [T-1:0] body;
        bit [T+95:0] line;
        bit [T/8+11:0] keys;
        bit [31:0] crc;
        int dw, tail;
        body[127:0]=request_header(words ? MWR : MRD,wide ? 64'h1_00000000 : 64'd0,
                                  0,16'h100,0,0,words ? words : 1,15,words>1 ? 15 : 0);
        body[23]=td;
        dw=wide ? 4 : 3;
        for (int i=0;i<words;i++) body[32*(dw+i)+:32]=32'hc0de0000+i;
        dw+=words;
        if (td) begin
            // Type[0] and EP are treated as ones for the end-to-end CRC.
            body[0]=1; body[22]=1;
            crc='1;
            for (int i=0;i<4*dw;i++) crc=crc_byte(crc,body[8*i+:8]);
            body[0]=0; body[22]=0;
            body[32*dw+:32]=~crc;
            dw++;
        end
        crc=seq_crc(number);
        for (int i=0;i<4*dw;i++) crc=crc_byte(crc,body[8*i+:8]);
        line[8*phase+:24]={number[7:0],4'd0,number[11:8],STP};
        line[8*(phase+3)+:T]=body;
        tail=phase+3+4*dw+4;
        line[8*(tail-4)+:40]={END_K,~crc ^ 32'(corrupt)};
        keys[phase]=1; keys[tail]=1;
        for (int i=0;i<=tail/B;i++) begin
            data=line[W*i+:W]; data_k=keys[B*i+:B];
            if (gaps && (i==2 || i>=tail/B-4/B)) beat(0,0,0,0);
            beat(1,i>=tail/B-4/B && i<tail/B,i==tail/B,corrupt);
        end
        if (seq!==number || dwords!==dw || tlp!==body)
            $fatal(1,"seq %h STP offset %0d expected %0d DW, got seq %h length %0d",number,phase,dw,seq,dwords);
        number++;
    endtask
    initial begin
        repeat(2) @(negedge clk); rst_n=1;
        for (int p=0;p<B;p++) begin
            packet(p,0,0,0,0);
            packet(p,0,1,1,1);
            packet(p,1,0,1,1);
            packet(p,17,1,0,0);
            packet(p,128,0,0,1);
            packet(p,1024,1,1,1);
        end
        packet(B-1,2,0,0,1,1);
        beat(0,0,0,0);
        $display("PASS Gen1 x1 W%0d: all STP phases, 3/4 DW, TD, 4 KiB, gaps and bad LCRC",W);
        $finish;
    end
endmodule
