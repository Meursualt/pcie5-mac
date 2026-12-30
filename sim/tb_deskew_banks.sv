// Compare each accepted PIPE symbol with a linear queue. The model
// has no circular addresses, banks or visibility into the DUT storage.
module deskew_symbols #(parameter int N=16, W=32) (output bit done);
    localparam int B=W/8, D=N*B;
    bit clk, rst_n, clear, reversed;
    bit [N-1:0] active, start_block, ordered;
    bit [4:0] link_width;
    bit [3:0] lane_base;
    bit [N*W-1:0] data_in;
    bit [D-1:0] data_k, keep;
    wire valid, block_start, os_boundary, error;
    wire [N-1:0] mixed_data, available;
    wire [7*N-1:0] relative_space;
    wire [B-1:0] idle_symbols;
    wire [N*W-1:0] data_out;
    wire [D-1:0] k_out;
    pcie_deskew #(.LANES(N),.PIPE_WIDTH(W)) dut(.*);

    bit [10:0] q[N][64];
    int used[N], cycle;
    task automatic beat(input bit [D-1:0] mask, input bit [N-1:0] starts=0, marks=0,
                        input bit flush=0);
        bit [N-1:0] heads, tags, mixed;
        bit pop, over, fail, send_data, boundary;
        bit [B-1:0] idles;
        int lane, outpos, arriving;
        keep=mask; start_block=starts; ordered=marks; clear=flush;
        for (int k=0;k<D;k++) begin
            data_in[8*k+:8]=cycle%19<2 ? 0 : 8'(cycle*71+k*29);
            data_k[k]=cycle%19<2 ? cycle%19==1 && k/B==lane_base : (cycle+k)%7==1;
        end
        #1;
        pop=!flush && |active; heads=0; tags=0; over=0;
        for (int i=0;i<N;i++) begin
            if (relative_space[7*i+:7]!==7'(64-used[i]) || available[i]!==(used[i]>=B))
                $fatal(1,"W%0d cycle %0d lane %0d occupancy %0d",W,cycle,i,used[i]);
            if (active[i]) begin
                if (used[i]<B) pop=0;
                else {tags[i],heads[i]}=q[i][0][10:9];
                arriving=0;
                for (int j=0;j<B;j++) if (mask[i*B+j]) arriving++;
                if (used[i]+arriving>64) over=1;
            end
        end
        fail=pop ? ((|heads && heads!=active) || (|tags && tags!=active)) : !flush && over;
        mixed=pop && |tags ? heads & ~tags : 0;
        send_data=pop && !fail && !tags;
        boundary=pop && !fail && |tags;
        if ({error,valid,os_boundary,mixed_data}!=={fail,send_data,boundary,mixed} ||
            ((send_data || boundary) && block_start!==(heads!=0)))
            $fatal(1,"W%0d cycle %0d error=%b valid=%b OS=%b mixed=%h",W,cycle,error,valid,os_boundary,mixed_data);
        if (send_data || boundary) begin
            if ((k_out>>(link_width*B))!=='0) $fatal(1,"inactive K bits");
            idles='1;
            for (int j=0;j<B;j++) for (int i=0;i<link_width;i++) begin
                lane=lane_base+(reversed ? link_width-1-i : i);
                outpos=j*link_width+i;
                if ({k_out[outpos],data_out[8*outpos+:8]}!==q[lane][j][8:0])
                    $fatal(1,"W%0d cycle %0d lane %0d symbol %0d",W,cycle,lane,j);
                if (q[lane][j][8:0]!=0) idles[j]=0;
            end
            if (send_data && idle_symbols!==idles) $fatal(1,"W%0d cycle %0d idle",W,cycle);
        end
        // Retire before appending, even on a full lane.
        for (int i=0;i<N;i++) begin
            if (flush || fail || !active[i]) used[i]=0;
            else begin
                if (pop) begin
                    used[i]-=B;
                    for (int n=0;n<used[i];n++) q[i][n]=q[i][n+B];
                end
                for (int j=0;j<B;j++) if (mask[B*i+j]) begin
                    q[i][used[i]]={j==0 && marks[i],j==0 && starts[i],data_k[B*i+j],data_in[W*i+8*j+:8]};
                    used[i]++;
                end
            end
        end
        clk=1; #1; clk=0; #1; cycle++;
    endtask

    bit [D-1:0] sparse, fast, one;
    bit [N-1:0] leader;
    initial begin
        #1; clk=1; #1; clk=0; rst_n=1;
        for (int group=0;group<2;group++) begin
            reversed=group; link_width=group ? N/2 : N;
            lane_base=group ? N/2-1 : 0;
            active=((1<<link_width)-1)<<lane_base;
            leader=N'(1)<<lane_base;
            fast=D'((1<<B)-1)<<(B*lane_base);
            one=D'(1)<<(B*lane_base+B-1);
            beat('1,active); beat('1); beat('1,active,active); beat(0);

            // Every mask visits each bank offset. Permute each lane's
            // order independently, then advance all tails by one symbol.
            for (int r=0;r<64/B/B;r++) begin
                for (int m=0;m<(1<<B);m++) begin
                    for (int i=0;i<N;i++) sparse[B*i+:B]=B'(m+5*i);
                    beat(sparse);
                end
                for (int i=0;i<N;i++) sparse[B*i+:B]=B'(1)<<((i+r)%B);
                beat(sparse);
            end
            beat(0);
            // Fill the leader's last slot alone while the peers catch
            // up. Replace full words at capacity for a complete wrap.
            beat(fast,leader);
            repeat(64/B-2) beat(fast);
            beat(fast & ~one);
            beat(~fast | one,active ^ leader);
            repeat(64/B) beat('1);
            repeat(64/B-1) beat(~fast);
            beat(0);
            // The same single symbol is an overflow one beat earlier
            // than the first common read. Then discard a blocked prefix.
            repeat(64/B) beat(fast);
            beat(~fast | one);
            beat(one); beat('1); beat('1,'1,'1,1);
            // A held OS marker disagrees with the delayed data lanes.
            beat(fast,leader,leader); beat(~fast,active); beat('1);
            beat('1,leader); beat(0);
            beat('1,active); beat(0); beat(0);
        end
        $display("PASS x%0d W%0d deskew sparse keeps, full FIFO wrap and reversed subgroup",N,W);
        done=1;
    end
endmodule

module tb_deskew_banks;
    wire [2:0] done;
    for (genvar i=0;i<3;i++)
        deskew_symbols #(.N(4<<i),.W(8<<i)) test_width(done[i]);
    initial begin wait(&done); $finish; end
endmodule
