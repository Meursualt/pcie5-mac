// A full lane can accept another beat when the slowest lane catches up.
// Exercise continuous retirement, wrap, marker disagreement and overflow.
module deskew_capacity #(parameter int W=32, N=16) (output bit done);
    localparam int B=W/8, DEPTH=64;
    bit clk, rst_n, clear;
    bit [N-1:0] active='1, start_block, ordered;
    bit [4:0] link_width=N;
    bit [3:0] lane_base;
    bit reversed=1;
    bit [N*W-1:0] data_in;
    bit [N*B-1:0] data_k, keep;
    wire valid, block_start, os_boundary, error;
    wire [N*W-1:0] data_out;
    wire [N*B-1:0] k_out;
    wire [B-1:0] idle_symbols;
    int sent[N], taken;
    pcie_deskew #(.PIPE_WIDTH(W),.LANES(N),.DEPTH(DEPTH)) dut(.*,.mixed_data(),.available(),.relative_space());

    function automatic bit [7:0] value(input int lane, pos);
        if (pos%31==1 || pos%31==2) return 0;
        return 8'(lane*37+pos*13+(pos>>8));
    endfunction

    function automatic bit key(input int lane, pos);
        if (pos%31==1) return 0;
        if (pos%31==2) return lane==0;
        return (pos+lane)%7==0;
    endfunction

    task automatic beat(input bit [N-1:0] push, input bit retire, fault=0,
                        input int disagree=0);
        bit marker;
        for (int i=0;i<N;i++) begin
            keep[B*i+:B]={B{push[i]}};
            ordered[i]=(sent[i]/B)%17==5;
            start_block[i]=sent[i]%16==0;
            for (int j=0;j<B;j++) begin
                data_in[W*i+8*j+:8]=value(i,sent[i]+j);
                data_k[B*i+j]=key(i,sent[i]+j);
            end
            if (push[i]) sent[i]+=B;
        end
        if (disagree==1) ordered[0]=!ordered[0];
        if (disagree==2) start_block[0]=!start_block[0];
        #1;
        marker=(taken/B)%17==5;
        if (error!==fault || valid!==(retire && !marker) || os_boundary!==(retire && marker) ||
            (valid && block_start!==(taken%16==0)))
            $fatal(1,"W%0d controls at %d: fault %b data %b start %b OS %b",W,taken,error,valid,block_start,os_boundary);
        if (valid) for (int j=0;j<B;j++) begin
            if (idle_symbols[j]!==((taken+j)%31==1))
                $fatal(1,"W%0d Idle mask at %0d",W,taken+j);
            for (int i=0;i<N;i++)
                if (data_out[8*(N*j+N-1-i)+:8]!==value(i,taken+j) ||
                    k_out[N*j+N-1-i]!==key(i,taken+j))
                    $fatal(1,"W%0d lane %0d offset %0d",W,i,taken+j);
        end
        if (retire) taken+=B;
        clk=1; #1; clk=0; #1;
        if (fault || !rst_n || clear) begin
            for (int i=0;i<N;i++) sent[i]=0;
            taken=0;
        end
    endtask
    initial begin
        clear=1; beat(0,0); clear=0; rst_n=1;
        repeat(DEPTH/B) beat(~N'(1),0);
        beat(1,0);
        repeat(4*DEPTH/B) beat('1,1);
        repeat(DEPTH/B-1) beat(1,1);
        beat(0,1);
        beat(0,0);
        // Withhold the slow lane and exceed capacity by one beat.
        repeat(DEPTH/B) beat(~N'(1),0);
        beat(~N'(1),0,1);
        for (int mismatch=1;mismatch<=2;mismatch++) begin
            beat('1,0,0,mismatch);
            beat('1,0,1);
        end
        beat('1,0);
        beat(0,1);
        $display("PASS x%0d W%0d: deskew common Idle, full-rate wrap, overflow, conflicting markers and recovery",N,W);
        done=1;
    end
endmodule

module tb_deskew_full;
    wire [2:0] done;
    deskew_capacity #(.W(8),.N(2)) narrow(done[0]);
    deskew_capacity #(.W(16),.N(8)) halfword(done[1]);
    deskew_capacity #(.W(32),.N(16)) wide(done[2]);
    initial begin wait(&done); $finish; end
endmodule
