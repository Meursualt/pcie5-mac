// The same addresses arrive on opposite sides of an RP window update.
// A Posted write holds eight NP requests. The ninth reuses the first slot.
module tb_np_window_queue #(parameter bit DISABLE=0);
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit clk, rst_n, mem_p_ready, csr_write, restored;
    int accesses, replies, posts;
    wire cpl_ready=replies!=3 || restored;
    bit [11:0] csr_addr;
    bit [31:0] csr_wdata;
    bit [1:0] accept;
    bit [2*T-1:0] packets;
    bit [21:0] sizes;
    wire [POST_CFG_W-1:0] posted_cfg, rx_posted_cfg;
    wire [41:0] io_cfg;
    wire [1:0] np_route;
    for (genvar i=0;i<2;i++)
        assign np_route[i]=upstream_np(packets[T*i+:128],posted_cfg,io_cfg);
    wire [2:1] rx_oversize;
    wire [2:0] rx_tlp_valid, rx_ready, tx_valid;
    wire [3*T-1:0] rx_tlp, tx_tlp;
    wire [32:0] rx_dwords;
    wire [6:0] rx_cpl_level;
    wire [3:0] rx_cpl_prior, errors;
    wire old_post, rx_np_upstream, mem_p_valid, mem_np_valid, mem_np_io, mem_np_write, overflow;
    wire [63:0] mem_np_addr;
    wire [31:0] mem_np_wdata;
    always #5 clk=!clk;
    pcie_rx_queues #(.ROOT_PORT(1),.NT(2),.CPL_DEPTH(64),.POST_CFG_W(POST_CFG_W)) q(
        .clk,.rst_n,.link_up(rst_n),.accept,.np_route,.packets,.sizes,.posted_cfg,.rx_posted_cfg,.rx_oversize,
        .valid(rx_tlp_valid),.ready(rx_ready),.data(rx_tlp),.dwords(rx_dwords),.overflow,
        .old_post,.rx_np_upstream,.rx_cpl_level,.rx_cpl_prior);
    pcie_tl #(.ROOT_PORT(1)) rp(
        .clk,.rst_n,.tick_us(1'b0),.cpl_tick_us(1'b0),.link_up(rst_n),.dl_up(rst_n),.dl_active(rst_n),
        .state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd4),.outstanding(1'b0),.aspm_reject(1'b0),
        .posted_cfg,.rx_posted_cfg,.rx_oversize,.rx_np_upstream,.old_post,.rx_cpl_level,.rx_cpl_prior,.io_cfg,
        .rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,.tx_valid,.tx_tlp,.tx_ready({cpl_ready,2'b11}),
        .csr_write,.csr_addr,.csr_wdata,.csr_be(4'hf),.req_valid(1'b0),.irq_valid(1'b0),
        .turn_off(1'b0),.correctable(2'd0),.rejected_poison(2'b0),.fatal_error(2'd0),.errors,.mem_p_valid,.mem_p_ready,
        .mem_np_valid,.mem_np_addr,.mem_np_io,.mem_np_write,.mem_np_wdata,.mem_np_ready(1'b1),
        .mem_rsp_valid(1'b1),.mem_abort(1'b0),.mem_rdata(1024'h12345678));
    task automatic csr(input int addr, value);
        csr_write=1; csr_addr=addr; csr_wdata=value;
        @(negedge clk); csr_write=0;
    endtask
    task automatic windows(input bit mapped);
        csr('h020,mapped ? 'h10201020 : 'h0000fff0);
        csr('h024,mapped ? 'h10311031 : 'h0001fff1);
        csr('h01c,mapped ? 'h3111 : 'h3131);
        csr('h03c,mapped ? 0 : 'h40000);
    endtask
    task automatic enqueue(input int tag);
        packets[0+:128]=request_header(MRD,'h10200000,0,'h100,0,tag,1,15,0);
        packets[T+:128]=request_header(MRD,64'h1_10300000,0,'h100,0,tag+1,1,15,0);
        sizes={11'd4,11'd3}; accept=3; @(negedge clk);
        packets[0+:128]=request_header(IO_RD,'h1000,0,'h100,0,tag+2,1,15,0);
        packets[T+:128]=request_header(IO_WR,'h3100,0,'h100,0,tag+3,1,15,0);
        packets[T+96+:32]='hfeed1234;
        @(negedge clk); accept=0;
    endtask
    wire [127:0] cpl=tx_tlp[2*T+:128];
    always @(posedge clk) if (rst_n) begin
        if (overflow || |errors) $fatal(1,"queue or TL error");
        if (mem_p_valid && mem_p_ready) posts++;
        if (mem_np_valid) begin
            if (posts!=1) $fatal(1,"NP passed posted");
            case (accesses)
                0: if (mem_np_io || mem_np_addr!='h10200000) $fatal(1,"memory");
                1: if (mem_np_io || mem_np_addr!=64'h1_10300000) $fatal(1,"prefetchable");
                2: if (!mem_np_io || mem_np_write || mem_np_addr!='h1000) $fatal(1,"IO");
                3: if (!mem_np_io || !mem_np_write || mem_np_addr!='h3100 || mem_np_wdata!='hfeed1234) $fatal(1,"ISA");
                default: $fatal(1,"self-directed request reached host");
            endcase
            accesses++;
        end
        if (tx_valid[2] && cpl_ready) begin
            if (cpl[87:80]!==replies || cpl[55:53]!==(replies<4 ? SC : UR) ||
                cpl[7:0]!==(replies<3 ? CPLD : CPL))
                $fatal(1,"reply %0d tag=%0d status=%0d",replies,cpl[87:80],cpl[55:53]);
            replies<=replies+1;
        end
    end
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        csr(4,7); csr('h028,1); csr('h02c,1); windows(0);
        packets[0+:128]=request_header(MWR,'h40000000,0,'h100,0,0,1,15,0);
        sizes=4; accept=1; @(negedge clk); accept=0;
        enqueue(0); windows(1); enqueue(4);
        if (!mem_p_valid || rx_tlp_valid[1] || replies) $fatal(1,"missing Posted barrier");
        mem_p_ready=1;
        @(negedge clk);
        // The full queue's first reader frees the very slot now written.
        if (!rx_tlp_valid[1] || !rx_ready[1]) $fatal(1,"missing simultaneous NP pop");
        packets[0+:128]=request_header(MRD,'h10200000,0,'h100,0,8,1,15,0);
        sizes=3; accept=1; @(negedge clk); accept=0;
        // Keep the fourth reply stalled until the mapping changes again.
        wait(tx_valid[2] && replies==3); @(negedge clk);
        if (DISABLE) csr(4,4);
        else windows(0);
        restored=1;
        wait(replies==9); @(negedge clk);
        if (posts!=1 || accesses!=4) $fatal(1,"drain");
        $display("PASS RP saved routing: memory, 64-bit prefetchable, IO and ISA; four SC and five UR, DISABLE=%b",DISABLE);
        $finish;
    end
    initial #1000 $fatal(1,"timeout");
endmodule
