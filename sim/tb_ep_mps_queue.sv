// An earlier configuration write may retire while a Posted write waits
// at the application. Validate each payload at the MPS seen on arrival.
module tb_ep_mps_queue #(parameter bit POISON=0);
    import pcie_tlp_pkg::*;
    localparam int T=256*8+160;
    localparam logic [63:0] BASE=64'h1_00000000;
    bit clk, rst_n, accept, mem_p_ready, mem_rsp_valid;
    bit [T-1:0] packets;
    bit [10:0] sizes;
    wire [POST_CFG_W-1:0] posted_cfg, rx_posted_cfg;
    wire [2:1] rx_oversize;
    wire [2:0] rx_tlp_valid, rx_ready, mps, tx_valid;
    wire [3*T-1:0] rx_tlp, tx_tlp;
    wire [32:0] rx_dwords;
    wire [6:0] rx_cpl_level;
    wire [3:0] rx_cpl_prior, errors;
    wire old_post, rx_np_upstream, mem_rsp_ready, mem_p_valid;
    wire [10:0] mem_p_len;
    wire [63:0] mem_p_addr;
    wire [2047:0] mem_p_data;
    always #5 clk=!clk;
    pcie_rx_queues #(.TLP_W(T),.CPL_DEPTH(64),.POST_CFG_W(POST_CFG_W)) q(
        .clk,.rst_n,.link_up(rst_n),.accept,.packets,.sizes,.posted_cfg,.rx_posted_cfg,
        .valid(rx_tlp_valid),.ready(rx_ready),.data(rx_tlp),.dwords(rx_dwords),
        .old_post,.rx_np_upstream,.rx_cpl_level,.rx_cpl_prior,.rx_oversize);
    pcie_tl #(.MAX_PAYLOAD(256)) ep(
        .clk,.rst_n,.tick_us(1'b0),.cpl_tick_us(1'b0),.link_up(rst_n),.dl_up(rst_n),.dl_active(rst_n),
        .state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd4),.outstanding(1'b0),.aspm_reject(1'b0),
        .posted_cfg,.rx_posted_cfg,.rx_np_upstream,.old_post,.rx_cpl_level,.rx_cpl_prior,.rx_oversize,
        .rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,.tx_valid,.tx_tlp,.tx_ready(3'b111),
        .req_valid(1'b0),.irq_valid(1'b0),.turn_off(1'b0),.correctable(2'd0),.rejected_poison(2'b0),.fatal_error(2'd0),
        .mem_p_valid,.mem_p_ready,.mem_p_len,.mem_p_addr,.mem_p_data,.mps,.errors,
        .mem_np_ready(1'b1),.mem_rsp_valid,.mem_rsp_ready,.mem_abort(1'b0),.mem_rdata(2048'b0));

    task automatic put(input logic [T-1:0] packet, input int dw);
        accept=1; packets=packet; sizes=dw;
        @(negedge clk); accept=0;
    endtask
    task automatic config_write(input int addr, value);
        logic [127:0] h;
        h=request_header(CFG_WR,addr,16'h0100,0,0,1,1,15,0);
        put({value,h[95:0]},4);
    endtask
    task automatic check_status(input int addr, expected);
        put(request_header(CFG_RD,addr,16'h0100,0,0,3,1,15,0),3);
        wait(tx_valid[2]); @(negedge clk);
        if (tx_tlp[2*T+:8]!==CPLD || tx_tlp[2*T+96+:32]!==expected)
            $fatal(1,"config %h got %h expected %h",addr,tx_tlp[2*T+96+:32],expected);
    endtask
    int writes, faults;
    always @(posedge clk) if (rst_n) begin
        if (errors[2]) faults++;
        if (mem_p_valid && mem_p_ready) writes++;
    end
    bit [T-1:0] write_packet;
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        config_write('h014,1); repeat(3) @(negedge clk);
        config_write('h004,2); repeat(3) @(negedge clk);
        config_write('h068,'h20); repeat(3) @(negedge clk);
        if (mps!==1) $fatal(1,"MPS setup");
        put(request_header(MRD,BASE,0,0,0,2,1,15,0),4);
        wait(mem_rsp_ready); @(negedge clk);
        config_write('h068,0);
        write_packet={{64{32'hcafe0201}},request_header(MWR,BASE+256,0,0,0,0,64,15,15)};
        put(write_packet,68);
        if (!mem_p_valid || mps!=1) $fatal(1,"initial offer");
        if (POISON) begin
            write_packet[22]=1;
            put(write_packet,68);
        end
        mem_rsp_valid=1; @(negedge clk); mem_rsp_valid=0;
        repeat(4) @(negedge clk);
        if (mps!==0 || !mem_p_valid || mem_p_len!=64 || mem_p_addr!=BASE+256 ||
            mem_p_data!==write_packet[128+:2048] || faults)
            $fatal(1,"queued write after MPS change: mps=%0d valid=%b faults=%0d",mps,mem_p_valid,faults);
        mem_p_ready=1; @(negedge clk);
        if (POISON) begin
            if (mem_p_valid || errors!==4'b0010) $fatal(1,"queued poison errors=%b",errors);
            check_status('h068,'h00020000);
            check_status('h004,'h80100002);
            // Clear the old event before checking the newly oversized write.
            config_write('h068,'h00020000); repeat(2) @(negedge clk);
            config_write('h004,'h80000002); repeat(2) @(negedge clk);
        end
        put(write_packet,68);
        repeat(3) @(negedge clk);
        if (writes!=1 || faults!=1) $fatal(1,"writes=%0d faults=%0d",writes,faults);
        if (POISON) begin
            check_status('h068,'h00040000);
            check_status('h004,'h80100002);
        end
        $display("PASS EP MPS 256 to 128: stalled 4DW write, queued poison=%b, oversized write discarded",POISON);
        $finish;
    end
    initial #1000 $fatal(1,"stalled");
endmodule
