// Drive both sides of a Type 1 header, including a prefetchable range
// spanning the upper-address rollover at 8 GiB.
module tb_windows;
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit clk, rst_n, csr_write, req_valid, mem_rsp_valid;
    bit [11:0] csr_addr;
    bit [31:0] csr_wdata;
    bit [63:0] req_addr;
    bit [2:0] rx_tlp_valid;
    bit [3*T-1:0] rx_tlp;
    bit [32:0] rx_dwords;
    wire [2:0] tx_valid, rx_ready;
    wire [3*T-1:0] tx_tlp;
    wire [3:0] errors;
    wire req_ready, req_error, mem_np_write, mem_np_valid, mem_p_valid, mem_rsp_ready;
    wire [63:0] mem_np_addr, mem_p_addr;
    wire [1023:0] mem_p_data;
    bit mem_np_ready=1;
    wire mem_np_io;
    wire [3:0] mem_np_first_be;
    wire [31:0] mem_np_wdata;
    always #5 clk=!clk;
    wire [pcie_tlp_pkg::POST_CFG_W-1:0] posted_cfg;
    wire [41:0] io_cfg;
    pcie_tl #(.ROOT_PORT(1),.LANES(1)) rp(
        .posted_cfg,.io_cfg,.rx_posted_cfg(posted_cfg),
        .rx_np_upstream(pcie_tlp_pkg::upstream_np(rx_tlp[T+:128],posted_cfg,io_cfg)),.old_post(1'b0),
        .rx_cpl_prior('0),.rx_cpl_level(7'(rx_tlp_valid[2] && !rx_ready[2])),
        .clk,.rst_n,.tick_us(1'b0),.cpl_tick_us(1'b0),.link_up(rst_n),.dl_active(rst_n),.dl_up(rst_n),
        .outstanding(1'b0),.aspm_reject(1'b0),.state(pcie_pkg::L0),.gen(3'd5),
        .link_width(5'd1),.tx_precode(1'b0),.feature_valid(1'b0),.eq_status(12'hfff),
        .retimers(2'b0),.remote_features(23'd0),.lane_error(1'b0),.eq_event(3'd0),
        .enhanced_rx(2'd0),.bw_event(2'd0),.gen2_deemphasis(1'b0),.parity_error(1'b0),
        .first_parity_error(1'b0),.second_parity_error(1'b0),.trained_presets(15'h444),
        .margin_status(16'd0),.correctable(2'b0),.rejected_poison(2'b0),.fatal_error(2'b0),
        .tx_valid,.tx_ready(3'd7),.tx_tlp,.rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,
        .csr_write,.csr_addr,.csr_be(4'hf),.csr_wdata,.req_valid,.req_op(pcie_tlp_pkg::MWR),
        .req_addr,.req_target(16'd0),.req_cookie(16'd0),.req_len(11'd1),
        .req_first_be(4'hf),.req_last_be(4'h0),.req_data(1024'hfedc1234),.req_ready,.req_error,
        .rsp_ready(1'b1),.mem_p_valid,.mem_p_ready(1'b1),.mem_p_addr,.mem_p_data,
        .mem_np_ready,.mem_np_valid,.mem_np_write,.mem_np_addr,
        .mem_np_io,.mem_np_first_be,.mem_np_wdata,
        .mem_rsp_valid,.mem_rsp_ready,.mem_abort(1'b0),.mem_rdata(1024'h12345678),
        .irq_valid(1'b0),.turn_off(1'b0),.errors);
    task automatic write_reg(input logic [11:0] addr,input logic [31:0] value);
        csr_addr=addr; csr_wdata=value; csr_write=1;
        @(negedge clk); csr_write=0;
    endtask
    task automatic route(input logic [63:0] a,input bit down, up);
        logic [127:0] wr, rd;
        req_addr=a; req_valid=1; #1;
        if (!req_ready || req_error!==!down || tx_valid[0]!==down ||
            (down && address_of(tx_tlp[127:0])!==a)) $fatal(1,"downstream %h",a);
        @(negedge clk); req_valid=0;
        wr=request_header(MWR,a,0,16'h0100,0,0,1,15,0);
        rd=request_header(MRD,a,0,16'h0100,0,8'h87,1,15,0);
        rx_tlp=0; rx_tlp[127:0]=wr; rx_tlp[(wr[5] ? 128 : 96)+:32]=32'hcafefeed;
        rx_dwords[10:0]=4+wr[5]; rx_tlp_valid=1; #1;
        if (!rx_ready[0] || mem_p_valid!==up || errors!==(up ? 4'h0 : 4'ha) ||
            (up && (mem_np_valid || mem_p_addr!==a || mem_p_data[31:0]!==32'hcafefeed)))
            $fatal(1,"upstream write %h MSE=%b BME=%b expected=%b actual=%b errors=%h",
                   a,rp.memory_enable,rp.bus_master,up,mem_p_valid,errors);
        @(negedge clk);
        rx_tlp[T+:128]=rd; rx_dwords[21:11]=3+rd[5]; rx_tlp_valid=2; #1;
        if (!rx_ready[1] || errors || mem_np_valid) $fatal(1,"advisory read %h",a);
        @(negedge clk); rx_tlp_valid=0;
        if (mem_np_valid!==up || (up && (mem_np_write || mem_np_addr!==a))) $fatal(1,"upstream read %h",a);
        if (up) begin
            @(negedge clk); mem_rsp_valid=1;
            if (!mem_rsp_ready) $fatal(1,"no response slot");
            @(negedge clk); mem_rsp_valid=0;
        end
        if (tx_valid!==4 || tx_tlp[2*T+53+:3]!==(up ? SC : UR) || tx_tlp[2*T+80+:8]!==8'h87 ||
            tx_tlp[2*T+6]!==up || (up && tx_tlp[2*T+96+:32]!==32'h12345678))
            $fatal(1,"read Completion %h",a);
        @(negedge clk);
    endtask
    // No enabled byte may touch a device register, even if the read
    // normally consumes data or the target is holding off all operations.
    task automatic empty_io(input bit wr, allowed);
        mem_np_ready=0;
        rx_tlp[T+:128]=request_header(wr ? IO_WR : IO_RD,64'h1040,0,16'h100,0,8'h72,1,0,0);
        if (wr) rx_tlp[T+96+:32]=32'hffffffff;
        rx_dwords[11+:11]=3+wr; rx_tlp_valid=2; #1;
        if (!rx_ready[1] || errors) $fatal(1,"empty I/O was not accepted");
        @(negedge clk); rx_tlp_valid=0;
        if (mem_np_valid || mem_rsp_ready || tx_valid!==4 ||
            tx_tlp[2*T+:8]!==(wr || !allowed ? CPL : CPLD) ||
            tx_tlp[2*T+53+:3]!==(allowed ? SC : UR) ||
            tx_tlp[2*T+56+:8]!==4 || tx_tlp[2*T+80+:16]!==16'h0072 ||
            (!wr && allowed && (tx_tlp[2*T+24+:8]!==1 || tx_tlp[2*T+96+:32]!==0)))
            $fatal(1,"zero-BE I/O write=%b allowed=%b pending=%b cpl=%h",
                   wr,allowed,mem_np_valid,tx_tlp[2*T+:128]);
        @(negedge clk); mem_np_ready=1;
    endtask
    task automatic stalled_io(input bit wr);
        mem_np_ready=0;
        rx_tlp[T+:128]=request_header(wr ? IO_WR : IO_RD,64'h1040,0,16'h100,0,8'h67,1,5,0);
        if (wr) rx_tlp[T+96+:32]=32'hbadcafee;
        rx_dwords[11+:11]=3+wr; rx_tlp_valid=2;
        @(negedge clk); rx_tlp_valid=0;
        repeat(3) @(negedge clk);
        rx_tlp[127:0]=request_header(MWR,64'h70001000,0,16'h100,0,0,1,15,0);
        rx_tlp[127:96]=32'hcab01234; rx_dwords[10:0]=4; rx_tlp_valid=1;
        #1;
        if (!mem_np_valid || !mem_np_io || mem_np_write!=wr || mem_np_addr!=64'h1040 ||
            mem_np_first_be!=5 || (wr && mem_np_wdata!==32'hbadcafee) || !mem_p_valid ||
            !rx_ready[0] || mem_p_addr!=64'h70001000 || mem_p_data[31:0]!==32'hcab01234)
            $fatal(1,"Posted bypass during I/O write=%b",wr);
        @(negedge clk); rx_tlp_valid=0; mem_np_ready=1;
        @(negedge clk); mem_rsp_valid=1;
        if (!mem_rsp_ready || mem_np_valid) $fatal(1,"I/O handshake");
        @(negedge clk); mem_rsp_valid=0;
        if (tx_valid!==4 || tx_tlp[2*T+:8]!==(wr ? CPL : CPLD) || tx_tlp[2*T+53+:3]!=SC ||
            tx_tlp[2*T+80+:8]!=8'h67 || (!wr && tx_tlp[2*T+96+:32]!==32'h12345678))
            $fatal(1,"I/O Completion");
        @(negedge clk);
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        write_reg(12'h020,32'h80108000);
        write_reg(12'h024,32'h0001fff1);
        write_reg(12'h028,1); write_reg(12'h02c,2); write_reg(4,6);
        empty_io(0,1); empty_io(1,1);
        stalled_io(0); stalled_io(1);
        route(64'h7fff_fffc,0,1); route(64'h8000_0000,1,0);
        route(64'h801f_fffc,1,0); route(64'h8020_0000,0,1);
        route(64'h1_8000_0000,0,1);
        route(64'h1_ffef_fffc,0,1); route(64'h1_fff0_0000,1,0);
        route(64'h1_ffff_fffc,1,0); route(64'h2_0000_0000,1,0);
        route(64'h2_000f_fffc,1,0); route(64'h2_0010_0000,0,1);
        write_reg(12'h02c,1); route(64'h1_fff0_0000,0,1);
        write_reg(4,4); route(64'h8000_0000,0,1);
        write_reg(4,2); route(64'h8000_0000,1,0); route(64'h8020_0000,0,0);
        empty_io(0,0); empty_io(1,0);
        $display("PASS Type 1: zero-BE and stalled I/O and Posted writes, 32/64-bit windows, wrap and command bits");
        $finish;
    end
endmodule
