// Enumerate every supported contiguous lane group, independent of
// how training selects it. Drive the two directions independently.
module mapping #(parameter int N=16,W=32) (output bit done);
    localparam int B=W/8;
    bit [3:0] lane_base;
    bit [4:0] link_width;
    bit reversed;
    bit [N*W-1:0] tx_in, rx_in, tx_expect, rx_expect;
    bit [N*B-1:0] tx_k, rx_k, tx_keys, rx_keys;
    wire [N*W-1:0] tx_out, rx_out;
    wire [N*B-1:0] tx_ctrl, rx_ctrl;
    int cases;
    pcie_lane_map #(.LANES(N),.PIPE_WIDTH(W)) tx(.link_width,.lane_base,.reversed,
        .data_in(tx_in),.k_in(tx_k),.data_out(tx_out),.k_out(tx_ctrl));
    pcie_lane_map #(.LANES(N),.PIPE_WIDTH(W),.RX(1)) rx(.link_width,.lane_base,.reversed,
        .data_in(rx_in),.k_in(rx_k),.data_out(rx_out),.k_out(rx_ctrl));

    task automatic check(input int base, width, input bit reverse);
        int lane, pos;
        lane_base=base; link_width=width; reversed=reverse;
        tx_expect=0; rx_expect=0; tx_keys=0; rx_keys=0;
        for (int j=0;j<N*B;j++) begin
            tx_in[8*j+:8]=j+1;
            rx_in[8*j+:8]=255-j;
            tx_k[j]=(j+base+width)%3==0;
            rx_k[j]=(j+base+width)%5==1;
        end
        for (int n=0;n<B*width;n++) begin
            lane=base+(reverse ? width-1-n%width : n%width);
            pos=lane*B+n/width;
            tx_expect[8*pos+:8]=tx_in[8*n+:8]; tx_keys[pos]=tx_k[n];
            rx_expect[8*n+:8]=rx_in[8*pos+:8]; rx_keys[n]=rx_k[pos];
        end
        #1;
        if (tx_out!==tx_expect || rx_out!==rx_expect || tx_ctrl!==tx_keys || rx_ctrl!==rx_keys)
            $fatal(1,"x%0d W%0d base %0d width %0d reversed=%b",N,W,base,width,reverse);
        cases++;
    endtask
    initial begin
        check(0,0,0);
        for (int w=1;w<=N;w*=2)
            for (int base=0;base<=N-w;base++) begin
                check(base,w,0);
                check(base,w,1);
            end
        $display("PASS lane mapping x%0d W%0d: %0d full bidirectional comparisons",N,W,cases);
        done=1;
    end
endmodule

module tb_lane_map;
    wire [14:0] done;
    for (genvar n=0;n<5;n++) for (genvar w=0;w<3;w++)
        mapping #(.N(1<<n),.W(8<<w)) m(done[3*n+w]);
    initial begin wait(&done); $finish; end
endmodule
