module tb_reset_registers #(parameter bit RP_G3_FIRST=0);
    import pcie_pkg::*;
    import pcie_tlp_pkg::*;
    localparam bit EP=0, RP=1;
    localparam int T=1184;
    bit clk, rst_n, csr_write, req_valid, lane_error;
    always #5 clk=~clk;
    bit [11:0] addr;
    bit [3:0] be;
    bit [31:0] data;
    bit [2:0] op, gen=1, eq_event;
    bit [5:0] phase=DET_QUIET;
    wire [1:0] bridge_reset, root_irq, req_ready, req_error, rsp_valid, d3hot;
    wire [63:0] bar0[2];
    wire [31:0] csr_rdata[2];
    wire [2:0] tx_valid[2], rx_ready[2], rsp_status[2];
    wire [3*T-1:0] tx_tlp[2];
    wire [32:0] tx_dwords[2];
    wire [1023:0] rsp_data[2];
    // Model the PHY/DL boundary. Only the RP's Bridge Control drives Hot Reset.
    wire [5:0] state=bridge_reset[RP] ? HOT_RESET : phase;
    wire up=state==L0 || state==RC_CONFIG;

    for (genvar p=0;p<2;p++) begin : port
        wire [POST_CFG_W-1:0] posted_cfg;
        pcie_tl #(.ROOT_PORT(p==RP),.LANES(1)) dut(
            .clk,.rst_n,.tick_us(1'b0),.cpl_tick_us(1'b0),.state,.gen,.link_width(5'd1),
            .link_up(up),.dl_up(up),.dl_active(up),.aspm_reject(1'b0),.outstanding(1'b0),
            .tx_precode(1'b0),.feature_valid(1'b0),.remote_features(23'd0),.eq_event,
            .eq_status(12'd0),.enhanced_rx(2'd0),.bw_event(2'd0),.gen2_deemphasis(1'b0),
            .retimers(2'd0),.lane_error,.parity_error(1'b0),.first_parity_error(1'b0),
            .second_parity_error(1'b0),.trained_presets(15'h444),.margin_status(16'h9c38),
            .correctable(2'd0),.rejected_poison(2'b0),.fatal_error(2'd0),.bridge_reset(bridge_reset[p]),.root_irq(root_irq[p]),
            .tx_valid(tx_valid[p]),.tx_ready(rx_ready[1-p]),.tx_tlp(tx_tlp[p]),.tx_dwords(tx_dwords[p]),
            .rx_tlp_valid(tx_valid[1-p]),.rx_ready(rx_ready[p]),.rx_tlp(tx_tlp[1-p]),
            .rx_dwords(tx_dwords[1-p]),.posted_cfg,.rx_posted_cfg(posted_cfg),
            .rx_oversize(2'b00),.rx_np_upstream(posted_cfg[0]),.old_post(1'b0),.rx_cpl_prior(4'd0),.rx_cpl_level(7'd0),
            .d3hot(d3hot[p]),.bar0(bar0[p]),
            .csr_write(p==RP && csr_write),.csr_addr(addr),.csr_be(be),.csr_wdata(data),.csr_rdata(csr_rdata[p]),
            .req_valid(p==RP && req_valid),.req_op(op),.req_addr({52'd0,addr}),.req_target(16'h0100),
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
            if (rsp_status[RP]!==SC) $fatal(1,"EP %h status %h",off,rsp_status[RP]);
            got=rsp_data[RP][31:0];
        end
        if (!wr && got!==value) $fatal(1,"RP=%b %h got %h expected %h",rp,off,got,value);
        @(negedge clk); csr_write=0;
    endtask
    task automatic train;
        phase=POLL_CONFIG; @(negedge clk);
        phase=CFG_COMPLETE; @(negedge clk);
        phase=L0; @(negedge clk);
    endtask
    // Local EP mismatch and the corresponding received request at the RP.
    task automatic request_eq;
        for (int speed=3;speed<=4;speed++) begin
            gen=speed; phase=RC_CONFIG; eq_event=1<<(speed-3); lane_error=speed==3;
            @(negedge clk); phase=L0; eq_event=0; lane_error=0;
            @(negedge clk);
        end
    endtask
    task automatic pending(input bit rp, g3, g4, margin, input logic [5:0] control='h21);
        access(rp,0,'h090,{10'b0,g3,12'b0,margin,1'b0,rp,control});
        access(rp,0,'h16c,g4 ? 'h10 : 0);
        if (rp && root_irq[RP] !== (g3 || g4)) $fatal(1,"EQ interrupt");
    endtask
    task automatic clear_eq(input bit rp, g3);
        if (g3) access(rp,1,'h090,'h200000,4);
        else access(rp,1,'h16c,'h10,1);
    endtask
    initial begin
        repeat(2) @(negedge clk); rst_n=1; train();
        access(RP,1,'h018,'h10100);
        access(RP,1,'h020,'h8ff08000);
        access(RP,1,'h004,6,1);
        access(EP,1,'h010,'h81234000);
        access(EP,1,'h014,1);
        access(EP,1,'h004,6,1);
        access(RP,1,'h124,2,1);
        request_eq();
        access(RP,1,'h090,'h121,3);
        access(EP,1,'h090,'h121,3);

        // No_Soft_Reset. Access the EP while the upstream bridge is in D0.
        access(EP,1,'h044,3,1); access(EP,0,'h044,'hb);
        pending(EP,1,1,1);
        access(RP,1,'h044,'h103,3); access(RP,0,'h044,'h10b);
        pending(RP,1,1,1);
        access(RP,1,'h044,0,1); access(RP,0,'h044,'h108);
        access(EP,1,'h044,0,1); access(EP,0,'h044,8);
        access(EP,0,'h004,'h100006); access(EP,0,'h010,'h8123400c); access(EP,0,'h014,1);
        pending(EP,1,1,1);
        pending(RP,1,1,1);

        access(EP,1,'h044,3,1);
        if ({d3hot[EP],bar0[EP]}!=={1'b1,64'h181234000}) $fatal(1,"EP before Hot Reset");
        access(RP,1,'h03c,'h400000,4);
        access(RP,0,'h03c,'h400100);
        if ({d3hot[EP],bar0[EP]}!==0) $fatal(1,"EP still configured during Hot Reset");
        access(RP,0,'h004,'h180006);
        pending(RP,1,1,1);
        phase=DET_QUIET; gen=1;
        access(RP,1,'h03c,0,4);
        @(negedge clk); train();
        access(RP,0,'h018,'h10100); access(RP,0,'h020,'h8ff08000); access(RP,0,'h044,'h108);
        access(RP,0,'h124,2);
        access(EP,0,'h044,8); access(EP,0,'h004,'h100000);
        access(EP,0,'h010,'hc); access(EP,0,'h014,0);
        pending(RP,1,1,0); pending(EP,1,1,0);

        // Wrong byte enable, then clear the two sources in opposite orders.
        access(EP,1,'h090,'h200000,8); pending(EP,1,1,0);
        clear_eq(EP,!RP_G3_FIRST); clear_eq(RP,RP_G3_FIRST);
        pending(RP,!RP_G3_FIRST,RP_G3_FIRST,0); pending(EP,RP_G3_FIRST,!RP_G3_FIRST,0);
        clear_eq(RP,!RP_G3_FIRST); clear_eq(EP,RP_G3_FIRST);
        pending(RP,0,0,0); pending(EP,0,0,0);
        access(RP,0,'h128,1); access(EP,0,'h128,1);
        access(RP,1,'h128,1,1); access(EP,1,'h128,1,1);
        access(RP,0,'h128,0); access(EP,0,'h128,0);

        // Repopulate regular and sticky state before Fundamental Reset.
        access(EP,1,'h010,'h81234000); access(EP,0,'h010,'h8123400c);
        access(RP,1,'h090,'h24,1); access(EP,1,'h090,'h24,1);
        request_eq();
        pending(RP,1,1,0,'h24); pending(EP,1,1,0,'h24);
        access(RP,0,'h128,1); access(EP,0,'h128,1);
        // Keep the link inputs up for one clock to isolate Fundamental Reset.
        rst_n=0; @(negedge clk);
        if (bar0[EP]!==0 || root_irq[RP]!==0) $fatal(1,"Fundamental Reset before Detect");
        phase=DET_QUIET; gen=1; @(negedge clk); rst_n=1; train();
        access(RP,0,'h018,0); access(RP,0,'h020,'hfff0); access(RP,0,'h004,'h100000);
        access(RP,0,'h044,8); access(RP,0,'h124,0);
        access(RP,1,'h018,'h10100);
        access(EP,0,'h010,'hc);
        pending(RP,0,0,0,5); pending(EP,0,0,0,5);
        access(RP,0,'h128,0); access(EP,0,'h128,0);
        $display("PASS TL pair D3hot, Secondary Bus Reset, sticky EQ W1C RP_G3_FIRST=%b and Fundamental Reset",RP_G3_FIRST);
        $finish;
    end
    initial #10000 $fatal(1,"configuration timeout at %h",addr);
endmodule
