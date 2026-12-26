module tl_events #(parameter bit ROOT=0)(input logic clk,output logic done);
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit rst_n, csr_write, req_valid, irq_valid, turn_off, outstanding;
    bit [11:0] csr_addr;
    bit [31:0] csr_wdata;
    bit [2:0] tx_ready=7, rx_tlp_valid;
    bit [3*T-1:0] rx_tlp;
    bit [32:0] rx_dwords;
    wire [2:0] tx_valid, rx_ready;
    wire [3*T-1:0] tx_tlp;
    wire [31:0] csr_rdata;
    wire req_ready, irq_ready, root_irq, system_error, turn_off_ack;
    wire [3:0] intx;
    wire [15:0] bdf;
    pcie_tl #(.ROOT_PORT(ROOT),.LANES(1)) dut(
        .clk,.rst_n,.tick_us(1'b0),.link_up(1'b1),.dl_active(1'b1),.dl_up(1'b1),.outstanding,
        .state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd1),.tx_precode(1'b0),.feature_valid(1'b0),
        .eq_status(12'hfff),.retimers(2'b0),.remote_features(23'd0),.lane_error(1'b0),
        .parity_error(1'b0),.trained_presets(12'h444),.margin_status(16'h9c38),
        .correctable(1'b0),.fatal_error(1'b0),.tx_valid,.tx_ready,.tx_tlp,.rx_tlp_valid,.rx_ready,
        .rx_tlp,.rx_dwords,.csr_write,.csr_addr,.csr_be(4'hf),.csr_wdata,.csr_rdata,
        .req_valid,.req_op(pcie_tlp_pkg::MWR),.req_addr(64'h10000),.req_target(16'd0),
        .req_cookie(16'd0),.req_len(11'd1),.req_first_be(4'hf),.req_last_be(4'h0),
        .req_data(1024'hfeedface),.req_ready,.rsp_ready(1'b1),.mem_ready(1'b1),
        .mem_rsp_valid(1'b0),.mem_rdata(1024'd0),.mem_abort(1'b0),.irq_valid,
        .irq_ready,.root_irq,.system_error,.intx,.turn_off,.turn_off_ack,.bdf);

    task automatic config_access(input logic [11:0] off,input logic wr, input logic [31:0] value);
        logic [127:0] hdr;
        if (ROOT) begin
            csr_write=wr; csr_addr=off; csr_wdata=value; #1;
            if (!wr && csr_rdata!==value) $fatal(1,"RP %h got %h expected %h",off,csr_rdata,value);
            @(negedge clk); csr_write=0;
        end else begin
            hdr=request_header(wr ? CFG_WR : CFG_RD,off,16'h0100,0,0,0,1,15,0);
            rx_tlp[T+:128]={value,hdr[95:0]};
            rx_dwords[21:11]=wr ? 4 : 3;
            rx_tlp_valid=2;
            @(negedge clk); rx_tlp_valid=0;
            if (!tx_valid[2] || tx_tlp[2*T+53+:3]!=0 ||
                (!wr && tx_tlp[2*T+96+:32]!==value)) $fatal(1,"EP %h got %h",off,tx_tlp[2*T+96+:32]);
            @(negedge clk);
        end
    endtask
    task automatic post(input logic [127:0] pkt);
        rx_tlp[127:0]=pkt; rx_dwords[10:0]=4; rx_tlp_valid=1;
        #1;
        if (!rx_ready[0]) $fatal(1,"unexpected P stall");
        @(negedge clk); rx_tlp_valid=0;
    endtask
    initial begin
        logic [127:0] h;
        done=0; repeat(2) @(negedge clk); rst_n=1;
        config_access(4,1,32'h46);
        h=request_header(MWR,0,0,0,0,0,1,15,0); h[22]=1;
        post(h);
        if (ROOT) begin
            config_access(12'h01c,0,32'h800001f1);
            config_access(12'h03c,1,32'h10000);
            config_access(12'h03c,0,32'h10000);
            config_access(12'h07c,1,15);
            post(message_header(16'h0100,4,8'h22));
            if (intx!==4 || !root_irq) $fatal(1,"assert INTC");
            post(message_header(16'h0100,4,8'h26));
            if (intx || root_irq) $fatal(1,"deassert INTC");
            post(message_header(16'h100,0,8'h18));
            post(message_header(16'h200,0,8'h18));
            rx_tlp[127:0]=message_header(16'h300,0,8'h18); rx_tlp_valid=1;
            #1;
            if (rx_ready[0] || !root_irq) $fatal(1,"third PME overwritten");
            config_access(12'h080,0,32'h30100);
            config_access(12'h080,1,32'h10000);
            #1;
            if (!rx_ready[0]) $fatal(1,"blocked PME");
            @(negedge clk); rx_tlp_valid=0;
            config_access(12'h080,0,32'h30200);
            config_access(12'h080,1,32'h10000);
            config_access(12'h080,0,32'h10300);
            config_access(12'h080,1,32'h10000);
            if (root_irq) $fatal(1,"PME IRQ remained");
            rx_tlp[127:0]=message_header(16'h0100,0,8'h33); rx_tlp_valid=1; #1;
            if (!system_error) $fatal(1,"fatal report");
            @(negedge clk); rx_tlp_valid=0;
            outstanding=1; turn_off=1;
            repeat(3) @(negedge clk);
            if (|tx_valid) $fatal(1,"TurnOff sent before drain");
            turn_off=0; outstanding=0; #1;
            if (!tx_valid[0] || tx_tlp[127:0]!=message_header(0,3,8'h19)) $fatal(1,"TurnOff");
            @(negedge clk);
            post(message_header(16'h0100,5,8'h1b));
        end else begin
            config_access(4,0,32'h80100046);
            config_access(12'h054,1,32'hfee01000);
            config_access(12'h05c,1,32'h1234);
            config_access(12'h050,1,32'h10000);
            irq_valid=1; #1;
            if (!irq_ready || !tx_valid[0] || tx_tlp[127:96]!=32'h1234 ||
                address_of(tx_tlp[127:0])!=64'hfee01000) $fatal(1,"MSI format");
            @(negedge clk); irq_valid=0; req_valid=1; tx_ready=0;
            post(message_header(0,3,8'h19));
            irq_valid=1; tx_ready=7; #1;
            if (req_ready || irq_ready || !tx_valid[0] ||
                tx_tlp[127:0]!=message_header(bdf,5,8'h1b)) $fatal(1,"TurnOff Ack priority");
            @(negedge clk);
        end
        if (!turn_off_ack) $fatal(1,"TurnOff Ack");
        repeat(5) begin
            @(negedge clk);
            if (req_ready || irq_ready || |tx_valid) $fatal(1,"request after quiescence");
        end
        done=1;
    end
endmodule
module tb_tl;
    bit clk;
    always #5 clk=!clk;
    wire [1:0] done;
    tl_events #(0) ep(clk,done[0]);
    tl_events #(1) rp(clk,done[1]);
    initial begin
        wait(&done);
        $display("PASS TL events: parity, MSI, INTx, queued PME, error, TurnOff and request freeze");
        $finish;
    end
    initial #3000 $fatal(1,"TL event timeout");
endmodule
