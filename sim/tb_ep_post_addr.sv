// An NP read delays a configuration write. Later Posted writes reach
// the application first, where the head waits across the config change.
module tb_ep_post_addr #(parameter int MODE=0);
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    localparam logic [63:0] BASE=64'h1_00000200;
    localparam logic [63:0] MOVED=MODE==2 ? 64'h1_00000800 : 64'h2_00000200;
    bit clk, rst_n, accept, mem_p_ready, mem_rsp_valid, held;
    bit [T-1:0] packets;
    bit [10:0] sizes;
    wire [POST_CFG_W-1:0] posted_cfg, rx_posted_cfg;
    wire [2:1] rx_oversize;
    wire [2:0] rx_tlp_valid, rx_ready, tx_valid;
    wire [3*T-1:0] rx_tlp;
    wire [32:0] rx_dwords;
    wire [6:0] rx_cpl_level;
    wire [3:0] rx_cpl_prior, errors, mem_p_first_be;
    wire old_post, rx_np_upstream, mem_rsp_ready, mem_p_valid, d3hot;
    wire [63:0] mem_p_addr, bar0;
    wire [1023:0] mem_p_data;
    always #5 clk=!clk;
    pcie_rx_queues #(.CPL_DEPTH(64),.POST_CFG_W(POST_CFG_W)) q(
        .clk,.rst_n,.link_up(rst_n),.accept,.packets,.sizes,.posted_cfg,.rx_posted_cfg,.rx_oversize,
        .valid(rx_tlp_valid),.ready(rx_ready),.data(rx_tlp),.dwords(rx_dwords),
        .old_post,.rx_np_upstream,.rx_cpl_level,.rx_cpl_prior);
    pcie_tl #(.BAR0_BYTES(512)) ep(
        .clk,.rst_n,.tick_us(1'b0),.cpl_tick_us(1'b0),.link_up(rst_n),.dl_up(rst_n),.dl_active(rst_n),
        .state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd4),.outstanding(1'b0),.aspm_reject(1'b0),
        .posted_cfg,.rx_posted_cfg,.rx_oversize,.rx_np_upstream,.old_post,.rx_cpl_level,.rx_cpl_prior,
        .rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,.tx_valid,.tx_ready(3'b111),
        .req_valid(1'b0),.irq_valid(1'b0),.turn_off(1'b0),.correctable(2'd0),.rejected_poison(2'b0),.fatal_error(2'd0),
        .mem_p_valid,.mem_p_ready,.mem_p_addr,.mem_p_data,.mem_p_first_be,.errors,.d3hot,.bar0,
        .mem_np_ready(1'b1),.mem_rsp_valid,.mem_rsp_ready,.mem_abort(1'b0),.mem_rdata(1024'b0));
    task automatic put(input logic [T-1:0] packet, input int dw);
        accept=1; packets=packet; sizes=dw;
        @(negedge clk); accept=0;
    endtask
    task automatic cfg(input int addr, value);
        logic [127:0] h;
        h=request_header(CFG_WR,addr,16'h0100,0,0,1,1,15,0);
        put({value,h[95:0]},4);
    endtask
    task automatic store(input logic [63:0] addr, input int n);
        put({n,request_header(MWR,addr,0,0,0,0,1,5,0)},5);
    endtask
    int writes, rejects, replies;
    always @(posedge clk) if (rst_n) begin
        if (tx_valid[2]) replies++;
        if (errors[3]) rejects++;
        if (errors[2]) $fatal(1,"malformed");
        if (held && mem_p_valid!==1) $fatal(1,"mode %0d withdrew a stalled write, UR=%b",MODE,errors[3]);
        if (mem_p_valid) begin
            if (mem_p_addr!==(writes==0 ? BASE+508 : writes==1 ? BASE+16 : MOVED) ||
                mem_p_data[31:0]!==writes+1 || mem_p_first_be!==5) $fatal(1,"write %0d",writes);
            if (mem_p_ready) writes++;
        end
    end
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        cfg('h014,1); repeat(3) @(negedge clk);
        cfg('h010,'h200); repeat(3) @(negedge clk);
        cfg('h004,2); repeat(3) @(negedge clk);
        if (MODE==4) begin
            // Table 2-40 C2a: only the first write precedes the BAR change.
            store(BASE+508,1); held=1;
            cfg('h014,2); store(BASE+16,2);
            repeat(3) @(negedge clk);
            if (bar0!==BASE || replies!=3 || writes) $fatal(1,"configuration passed prior write");
            mem_p_ready=1; @(negedge clk); mem_p_ready=0;
            repeat(3) @(negedge clk);
            if (bar0!==MOVED || replies!=4 || writes!=1) $fatal(1,"configuration waited for later write");
            held=0; mem_p_ready=1; store(MOVED,3); repeat(3) @(negedge clk);
            if (writes!=3 || replies!=4 || rejects) $fatal(1,"delivery across BAR change");
            $display("PASS BAR write and Completion after prior Posted write, before later Posted write");
            $finish;
        end
        put(request_header(MRD,BASE,0,0,0,2,1,15,0),4);
        wait(mem_rsp_ready); @(negedge clk);
        case (MODE)
            0: cfg('h004,0);
            1: cfg('h044,3);
            2: cfg('h010,'h800);
            3: cfg('h014,2);
        endcase
        store(BASE+508,1); held=1;
        store(BASE+16,2);
        if (MODE>=2) store(MOVED,99);
        mem_rsp_valid=1; @(negedge clk); mem_rsp_valid=0;
        repeat(5) @(negedge clk);
        if (replies!=5 || rejects || d3hot!==(MODE==1) || bar0!==(MODE>=2 ? MOVED : BASE))
            $fatal(1,"configuration did not complete");
        held=0; mem_p_ready=1;
        store(BASE,99);
        if (MODE>=2) store(MOVED,3);
        repeat(5) @(negedge clk);
        if (writes!=(MODE>=2 ? 3 : 2) || rejects!=(MODE>=2 ? 2 : 1))
            $fatal(1,"writes=%0d UR=%0d",writes,rejects);
        $display("PASS EP config mode=%0d held and queued writes, delivered=%0d UR=%0d",MODE,writes,rejects);
        $finish;
    end
    initial #1000 $fatal(1,"stalled");
endmodule
