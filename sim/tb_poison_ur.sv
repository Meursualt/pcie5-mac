module tb_poison_ur #(parameter bit MIXED=0);
    import pcie_pkg::*;
    import pcie_tlp_pkg::*;
    localparam bit EP=0, RP=1;
    localparam int T=1184;
    bit clk, rst_n, csr_write, req_valid, probe, poison, atomic;
    always #5 clk=~clk;
    bit [11:0] addr;
    bit [3:0] be;
    bit [31:0] data;
    bit [2:0] op;
    wire [1:0] system_error, root_irq, req_ready, req_error, rsp_valid;
    wire [31:0] csr_rdata[2];
    wire [2:0] tx_valid[2], rx_ready[2], rsp_status[2];
    wire [3*T-1:0] tx_tlp[2];
    wire [32:0] tx_dwords[2];
    wire [1023:0] rsp_data[2];
    // Keep the RP's real requester ID and Tag. Inject a poisoned CfgWr0
    // to absent Function 1, or a 32-bit FetchAdd to the EP's BAR.
    wire post=MIXED && probe && tx_valid[RP][1];
    logic [3*T-1:0] to_ep;
    always @* begin
        to_ep=tx_tlp[RP];
        if (post) begin
            // Same cycle, independent poisoned MWr to a supported address.
            to_ep[127:0]=request_header(MWR,0,0,0,0,0,1,15,0);
            to_ep[22]=1;
        end
        if (probe) begin
            to_ep[T+22]=poison;
            if (atomic) begin
                to_ep[T+:8]=8'h4c;
                to_ep[T+56+:40]=0;
            end
        end
    end
    for (genvar p=0;p<2;p++) begin : port
        wire [POST_CFG_W-1:0] posted_cfg;
        pcie_tl #(.ROOT_PORT(p==RP),.LANES(1)) dut(
            .clk,.rst_n,.tick_us(1'b0),.cpl_tick_us(1'b0),.state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd1),
            .link_up(1'b1),.dl_up(1'b1),.dl_active(1'b1),.aspm_reject(1'b0),.outstanding(1'b0),
            .tx_precode(1'b0),.feature_valid(1'b0),.remote_features(23'd0),.eq_event(3'b0),
            .eq_status(12'd0),.enhanced_rx(2'd0),.bw_event(2'd0),.gen2_deemphasis(1'b0),
            .retimers(2'd0),.lane_error(1'b0),.parity_error(1'b0),.first_parity_error(1'b0),
            .second_parity_error(1'b0),.trained_presets(15'h444),.margin_status(16'h9c38),
            .correctable(2'd0),.rejected_poison(2'b0),.fatal_error(2'd0),.system_error(system_error[p]),.root_irq(root_irq[p]),
            .tx_valid(tx_valid[p]),.tx_ready(rx_ready[1-p]),.tx_tlp(tx_tlp[p]),.tx_dwords(tx_dwords[p]),
            .rx_tlp_valid(tx_valid[1-p] | {2'd0,p==EP && post}),.rx_ready(rx_ready[p]),
            .rx_tlp(p==EP ? to_ep : tx_tlp[EP]),.posted_cfg,.rx_posted_cfg(posted_cfg),
            .rx_dwords(p==EP && post ? {tx_dwords[RP][32:11],11'd4} : tx_dwords[1-p]),
            .rx_oversize(2'b00),.rx_np_upstream(posted_cfg[0]),.old_post(1'b0),.rx_cpl_prior(4'd0),.rx_cpl_level(7'd0),
            .csr_write(p==RP && csr_write),.csr_addr(addr),.csr_be(be),.csr_wdata(data),.csr_rdata(csr_rdata[p]),
            .req_valid(p==RP && req_valid),.req_op(op),.req_addr({52'd0,addr}),.req_target({15'h80,probe}),
            .req_cookie(16'd0),.req_len(11'd1),.req_first_be(be),.req_last_be(4'd0),.req_data({992'd0,data}),
            .req_ready(req_ready[p]),.req_error(req_error[p]),.rsp_valid(rsp_valid[p]),.rsp_ready(1'b1),
            .rsp_status(rsp_status[p]),.rsp_data(rsp_data[p]),.mem_p_ready(1'b1),.mem_np_ready(1'b1),
            .mem_rsp_valid(1'b0),.mem_abort(1'b0),.mem_rdata(1024'd0),.irq_valid(1'b0),.turn_off(1'b0));
    end

    task automatic access(input bit rp, wr, input logic [11:0] off, input logic [31:0] value,
                          input logic [3:0] enables=15);
        logic [31:0] got;
        addr=off; data=wr ? value : 0; be=enables;
        if (rp) begin
            csr_write=wr; #1; got=csr_rdata[RP];
        end else begin
            op=wr ? CFG_WR : CFG_RD; req_valid=1;
            do @(posedge clk); while (!req_ready[RP]);
            if (req_error[RP] || !tx_valid[RP][1] || tx_tlp[RP][T+:8]!==(wr ? 8'h44 : 8'h04))
                $fatal(1,"missing Cfg0 at %h",off);
            @(negedge clk); req_valid=0;
            do @(posedge clk); while (!rsp_valid[RP]);
            if (rsp_status[RP]!==(probe ? UR : SC)) $fatal(1,"EP %h status %h",off,rsp_status[RP]);
            got=rsp_data[RP][31:0];
        end
        if (!wr && got!==value) $fatal(1,"RP=%b %h got %h expected %h",rp,off,got,value);
        @(negedge clk); csr_write=0;
    endtask
    int messages, alerts;
    always @(posedge clk) if (rst_n) begin
        if (tx_valid[EP][0]) begin
            if (tx_tlp[EP][127:0]!==128'h0000000000000000_31000001_00000030 ||
                tx_dwords[EP][10:0]!==4) $fatal(1,"ERR_NONFATAL header");
            messages++;
        end
        if (system_error[RP]) alerts++;
        if (|root_irq || tx_valid[RP][0]) $fatal(1,"unexpected interrupt or downstream message");
    end

    task automatic check(input bit poisoned, fetch, input logic [3:0] ctl,
                         input bit serr, bridge, primary, root_enable);
        bit send_err, forward;
        send_err=poisoned && (serr || ((MIXED || ctl[3]) && ctl[1]));
        forward=send_err && bridge;
        access(RP,1,'h004,'h40000000 | (primary<<8));
        access(RP,1,'h01c,'h60000000,8);
        access(RP,1,'h03c,bridge<<17,4);
        access(RP,1,'h068,primary ? 0 : 2);
        access(RP,1,'h07c,root_enable ? 2 : 5);
        access(EP,1,'h004,'hc0000002 | (serr<<8));
        access(EP,1,'h068,'hf0000 | ctl);
        messages=0; alerts=0;
        probe=1; poison=poisoned; atomic=fetch;
        access(EP,1,'h010,'h1000);
        probe=0;
        access(EP,0,'h068,(poisoned ? 'ha0000 : 0) | ctl);
        access(EP,0,'h010,'hc);
        access(EP,0,'h004,'h100002 | (serr<<8) | (poisoned<<31) | ((send_err && serr)<<30));
        access(RP,0,'h01c,'h200001f1 | (send_err<<30));
        access(RP,0,'h004,'h100000 | (primary<<8) | ((forward && primary)<<30));
        access(RP,0,'h068,primary ? 0 : 2);
        if (messages!=send_err || alerts!=(forward && root_enable))
            $fatal(1,"ERR_NONFATAL count %0d system alerts %0d",messages,alerts);
    endtask
    initial begin
        repeat(2) @(negedge clk); rst_n=1;
        access(RP,1,'h018,'h10100);
        if (MIXED) begin
            // URRE is clear. Only the separate poisoned MWr can send a Message.
            check(1,0,2,0,1,0,1);
            check(1,1,2,0,1,1,1);
        end else begin
            // Clean UR stays advisory. A poisoned UR records status even when masked.
            check(0,0,'ha,1,1,1,1);
            check(1,0,2,0,1,1,1);
            check(1,0,8,0,1,1,1);
            check(1,0,'ha,0,1,0,1);
            check(1,1,0,1,0,1,1);
            check(1,1,0,1,1,1,0);
            check(1,1,0,1,1,1,1);
        end
        $display("PASS TL pair poisoned UR reporting and bridge System Error controls MIXED=%b",MIXED);
        $finish;
    end
    initial #10000 $fatal(1,"configuration timeout at %h",addr);
endmodule
