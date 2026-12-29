// Three packets can end in one x16 beat. Dropping one must not alter
// the data or Posted ordering dependencies of its two neighbours.
module tb_traffic;
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit clk, rst_n;
    bit [2:0] accept, ready;
    bit [3*T-1:0] packets;
    bit [32:0] sizes;
    wire [2:0] valid;
    wire [1:0] rx_cpl_prior;
    wire [3*T-1:0] data;
    wire overflow, malformed_tlp;
    always #5 clk=!clk;
    pcie_rx_queues #(.NT(3),.DEPTH(2),.CPL_DEPTH(2)) queue(
        .clk,.rst_n,.link_up(rst_n),.accept,.packets,.sizes,.rx_cpl_prior,.valid,.ready,.data,.overflow,.malformed_tlp);
    task automatic offer(input logic [2:0] tc, input int invalid_slot=3);
        logic [127:0] wr,rd;
        logic [95:0] cpl;
        wr=request_header(MWR,32'h120,0,16'h100,0,0,1,15,0);
        wr[127:96]=32'h12345678;
        rd=request_header(MRD,32'h140,0,16'h100,0,8'h42,1,15,0);
        wr[14:12]=tc;
        {rd[15],rd[14:12],rd[11]}={1'b1,tc+3'd1,1'b1};
        cpl=completion_header(rd[63:0],16'h200,UR,0,4,0);
        cpl[14:12]=tc+3'd2;
        packets={T'(cpl),T'(rd),T'(wr)}; sizes={11'd3,11'd3,11'd4};
        if (invalid_slot<3) packets[T*invalid_slot+:8]=8'h90; // unsupported prefix
        accept=7; #1;
        if (malformed_tlp!==(invalid_slot<3) || overflow) $fatal(1,"TC classification");
        @(negedge clk); accept=0;
        if (invalid_slot==0) begin
            if (valid!==6 || rx_cpl_prior!==0) $fatal(1,"dropped Posted packet still blocks");
        end else begin
            if (valid!==(invalid_slot==2 ? 1 : 5) || data[127:0]!==wr ||
                (valid[2] && (rx_cpl_prior!==1 || data[2*T+:96]!==cpl)))
                $fatal(1,"Posted order or early Completion");
            ready=1; @(negedge clk); ready=0;
            if (valid!==(invalid_slot==1 ? 4 : invalid_slot==2 ? 2 : 6) ||
                (valid[2] && rx_cpl_prior!==0)) $fatal(1,"queue release %b",valid);
        end
        if ((valid[1] && data[T+:96]!==rd[95:0]) || (valid[2] && data[2*T+:96]!==cpl))
            $fatal(1,"TC or 10-bit Tag damaged");
        ready=7; @(negedge clk); ready=0;
        if (valid || malformed_tlp) $fatal(1,"phantom packet");
    endtask
    function automatic logic [T-1:0] packet(input int cls, num);
        logic [127:0] h;
        h=request_header(cls==0 ? MWR : MRD,64'(4*num),0,16'h100,0,8'(num),1,15,0);
        if (cls==0) h[127:96]=num;
        if (cls==2) return T'(completion_header(h[63:0],16'h200,UR,0,4,0));
        return T'(h);
    endfunction
    task automatic collide(input int cls);
        int other;
        other=(cls+1)%3;
        packets={T'(0),packet(cls,2),packet(cls,1)};
        sizes={11'd0,11'(cls==0 ? 4 : 3),11'(cls==0 ? 4 : 3)};
        accept=3; @(negedge clk);
        if (!valid[cls] || data[cls*T+:T]!==packet(cls,1)) $fatal(1,"fill %0d",cls);
        // Retire one, accept one, reject the next. The third packet
        // belongs to a different queue and must still make progress.
        ready=1<<cls; accept=7;
        packets={packet(other,8),packet(cls,4),packet(cls,3)};
        sizes[32:22]=other==0 ? 4 : 3;
        #1;
        if (!overflow || malformed_tlp) $fatal(1,"missing overflow %0d",cls);
        @(negedge clk); accept=0; ready=0;
        for (int n=2;n<=3;n++) begin
            #1;
            if (overflow || !valid[cls] || data[cls*T+:T]!==packet(cls,n))
                $fatal(1,"retirement lost at queue %0d item %0d",cls,n);
            if (valid[other]!=(cls!=0)) $fatal(1,"Posted dependency %0d",cls);
            ready=1<<cls; @(negedge clk);
        end
        if (valid!==(3'b001<<other) || data[other*T+:T]!==packet(other,8))
            $fatal(1,"blocked neighbour of queue %0d",cls);
        ready=7; @(negedge clk); ready=0;
        if (valid) $fatal(1,"overflow packet was delivered");
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        for (int i=0;i<8;i++) offer(i[2:0]);
        for (int i=0;i<3;i++) offer(7,i);
        for (int i=0;i<3;i++) collide(i);
        $display("PASS overflow: exactly-once retirement, capacity and independent queues");
        $display("PASS mixed TC queue: TC0..7, VC0 order, invalid neighbours and 10-bit tags preserved");
        $finish;
    end
endmodule
