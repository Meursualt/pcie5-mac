module tl_events #(parameter bit ROOT=0, VDM=0, CPL_PARITY=0, REQ_PARITY=0, D0_READY=0, HINTS=0, CFG_ZERO=0, BDF_LIVE=0)(input logic clk,output logic done);
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit rst_n, csr_write, req_valid, irq_valid, turn_off, outstanding;
    bit [1:0] correctable, fatal_error;
    bit [2:0] operation=MWR;
    bit [63:0] address=64'h10000;
    bit [10:0] words=1;
    bit [3:0] first_be=15, last_be;
    bit [11:0] csr_addr;
    bit [3:0] csr_be;
    bit [31:0] csr_wdata;
    bit [2:0] tx_ready=7, rx_tlp_valid;
    bit [3*T-1:0] rx_tlp;
    bit [32:0] rx_dwords;
    wire [2:0] tx_valid, rx_ready;
    wire [3*T-1:0] tx_tlp;
    wire [31:0] csr_rdata;
    wire req_ready, req_error, irq_ready, root_irq, system_error, turn_off_ack;
    wire [3:0] intx;
    wire [15:0] bdf;
    bit [15:0] req_cookie;
    wire [15:0] rsp_cookie;
    wire [3:0] errors;
    bit mem_rsp_valid, mem_abort;
    wire rsp_valid, rsp_poisoned;
    wire [1023:0] rsp_data;
    wire [2:0] rsp_status;
    wire root_msi_write;
    wire [63:0] root_msi_address;
    wire [31:0] root_msi_data;
    bit [1:0] bw_event;
    bit [2:0] eq_event;
    bit connected=1, phy_ready;
    bit [5:0] training_state=pcie_pkg::DET_QUIET;
    bit aspm_reject;
    wire [pcie_tlp_pkg::POST_CFG_W-1:0] posted_cfg;
    wire [41:0] io_cfg;
    pcie_tl #(.ROOT_PORT(ROOT),.LANES(1)) dut(
        .posted_cfg,.io_cfg,.rx_posted_cfg(posted_cfg),
        .rx_np_upstream(pcie_tlp_pkg::upstream_np(rx_tlp[T+:128],posted_cfg,io_cfg)),.old_post(1'b0),
        .rx_cpl_prior('0),.rx_cpl_level(7'(rx_tlp_valid[2] && !rx_ready[2])),
        .clk,.rst_n,.aspm_reject,.tick_us(1'b0),.cpl_tick_us(1'b0),.link_up(connected || phy_ready),.dl_active(connected),.dl_up(connected),.outstanding,
        .state(connected ? pcie_pkg::L0 : training_state),
        .gen(3'd5),.link_width(5'd1),.tx_precode(1'b0),.feature_valid(1'b0),
        .eq_status(12'hfff),.retimers(2'b0),.remote_features(23'd0),.lane_error(1'b0),
        .eq_event,.enhanced_rx(2'd0),.bw_event,.gen2_deemphasis(1'b0),
        .parity_error(1'b0),.first_parity_error(1'b0),.second_parity_error(1'b0),
        .trained_presets(15'h0444),.margin_status(16'h9c38),
        .correctable,.rejected_poison(2'b0),.fatal_error,.tx_valid,.tx_ready,.tx_tlp,.rx_tlp_valid,.rx_ready,
        .rx_tlp,.rx_dwords,.csr_write,.csr_addr,.csr_be,.csr_wdata,.csr_rdata,
        .req_valid,.req_op(operation),.req_addr(address),.req_target(16'h0100),
        .req_cookie,.rsp_cookie,.req_len(words),.req_first_be(first_be),.req_last_be(last_be),
        .req_data(1024'hfeedface),.req_ready,.req_error,.rsp_ready(1'b1),.mem_p_ready(1'b1),.mem_np_ready(1'b1),
        .rsp_valid,.rsp_data,.rsp_status,.rsp_poisoned,.errors,
        .root_msi_write,.root_msi_address,.root_msi_data,
        .mem_rsp_valid,.mem_rdata(1024'd0),.mem_abort,.irq_valid,
        .irq_ready,.root_irq,.system_error,.intx,.turn_off,.turn_off_ack,.bdf);

    task automatic config_access(input logic [11:0] off,input logic wr, input logic [31:0] value,
                                 input logic [3:0] enables=15, input logic [15:0] target=16'h0100);
        logic [127:0] hdr;
        if (ROOT) begin
            csr_write=wr; csr_addr=off; csr_wdata=value; csr_be=enables; #1;
            if (!wr && csr_rdata!==value) $fatal(1,"RP %h got %h expected %h",off,csr_rdata,value);
            @(negedge clk); csr_write=0;
        end else begin
            hdr=request_header(wr ? CFG_WR : CFG_RD,off,target,0,0,0,1,enables,0);
            rx_tlp[T+:128]={value,hdr[95:0]};
            rx_dwords[21:11]=wr ? 4 : 3;
            rx_tlp_valid=2;
            @(negedge clk); rx_tlp_valid=0;
            if (tx_valid[2]!==1'b1 || tx_tlp[2*T+53+:3]!==3'b000 ||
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
    task automatic accept_rx(input logic [2:0] channels, input logic [3:0] expected, input bit expect_uc=0);
        rx_tlp_valid=channels; #1;
        if (BDF_LIVE && channels[2] && dut.unexpected_cpl!==expect_uc) $fatal(1,"Transaction ID check");
        if (REQ_PARITY && system_error!==(ROOT && expected[1]))
            $fatal(1,"%m Non-Fatal gate");
        if ((channels & rx_ready)!==channels || errors!==expected)
            $fatal(1,"%m ready %b errors %b expected %b",rx_ready,errors,expected);
        @(negedge clk); rx_tlp_valid=0;
    endtask
    // Base 5.0 2.2.5 and 2.2.6.2. A successful zero-byte CfgWr0
    // captures a new BDF while preserving both RW and RW1C fields.
    task automatic cfg_zero;
        logic [127:0] hdr;
        config_access(12'h068,1,0);
        correctable=1; @(negedge clk); correctable=0;
        if (bdf!==16'h0100) $fatal(1,"initial BDF");
        config_access(12'h068,0,32'h00010000);
        for (int i=0;i<4;i++) begin
            // Clean, absent Function 7, poisoned, then illegal Last BE.
            hdr=request_header(CFG_WR,12'h068,i==0 ? 16'h0200 : i==1 ? 16'h0307 : 16'h0300,
                               0,0,0,1,0,i==3);
            hdr[22]=i==2;
            rx_tlp[T+:128]={32'hffffffff,hdr[95:0]};
            rx_dwords[21:11]=4;
            accept_rx(2,i<2 ? 0 : i==2 ? 2 : 4);
            if (bdf!==16'h0200 || tx_valid!==(i==3 ? 0 : 4) ||
                (i!=3 && (dut.tx_dwords[32:22]!==3 ||
                          tx_tlp[2*T+:96]!==completion_header(hdr[63:0],16'h0200,i==0 ? SC : UR,0,4,0))))
                $fatal(1,"CfgWr0 case %0d BDF %h valid %b Cpl %h",i,bdf,tx_valid,tx_tlp[2*T+:96]);
            @(negedge clk);
            config_access(12'h068,0,i<2 ? 32'h00010000 : i==2 ? 32'h00030000 : 32'h00070000,15,16'h0200);
        end
    endtask
    // Base 5.0 2.2.6.2 and 2.3.2. Keep the original Transaction ID across
    // a zero-byte CfgWr0 that assigns the next read a different Requester ID.
    task automatic live_bdf;
        logic [95:0] reply[0:1];
        config_access(4,1,6);
        operation=MRD;
        for (int i=0;i<2;i++) begin
            if (i==1) config_access(12'h068,1,32'hffffffff,0,16'h0200);
            req_cookie=i[15:0]; req_valid=1; #1;
            if ({req_ready,req_error,tx_valid}!==5'b10010 ||
                tx_tlp[T+32+:24]!=={i[7:0],i==0 ? 16'h0001 : 16'h0002})
                $fatal(1,"MRd %0d Requester ID or Tag",i);
            reply[i]=completion_header(tx_tlp[T+:64],0,SC,1,4,0);
            @(negedge clk); req_valid=0;
        end
        // New Requester ID with old Tag matches neither outstanding read.
        rx_dwords[32:22]=4;
        rx_tlp[2*T+:128]={32'hdeadbeef,reply[0]};
        rx_tlp[2*T+64+:16]=reply[1][79:64];
        accept_rx(4,0,1);
        if (rsp_valid!==1'b0) $fatal(1,"mixed Transaction ID reached application");
        config_access(12'h068,0,32'h00202810,15,16'h0200);
        for (int i=1;i>=0;i--) begin
            rx_tlp[2*T+:128]={32'ha5000000+i,reply[i]};
            accept_rx(4,0);
            if ({rsp_valid,rsp_poisoned}!==2'b10 || rsp_status!==SC || rsp_cookie!==i[15:0] ||
                rsp_data[31:0]!==32'ha5000000+i) $fatal(1,"MRd %0d response",i);
            config_access(12'h068,0,i==1 ? 32'h00202810 : 32'h00002810,15,16'h0200);
        end
    endtask
    // A poisoned Completion with an unused Tag is discarded. PCI parity
    // logging still sees the packet on the receiving side of the Port.
    task automatic stray_poison;
        logic [127:0] request;
        logic [11:0] status;
        logic [31:0] clean;
        status=ROOT ? 12'h01c : 12'h004;
        config_access(12'h068,1,15);
        if (ROOT) config_access(12'h07c,1,7);
        for (int parity=0;parity<2;parity++) begin
            if (ROOT) config_access(12'h03c,1,parity<<16);
            else config_access(4,1,6 | (parity<<6));
            clean=ROOT ? 32'h01f1 : 32'h00100006 | (parity<<6);
            request=request_header(MRD,0,0,bdf,0,8'h0d,1,15,0);
            rx_tlp[2*T+:128]={32'h12345678,completion_header(request[63:0],16'h0200,SC,1,4,0)};
            rx_dwords[32:22]=4;
            accept_rx(4,0);
            config_access(status,0,clean);
            rx_tlp[2*T+22]=1;
            accept_rx(4,0);
            if (rsp_valid || tx_valid || system_error) $fatal(1,"unexpected poisoned Completion escaped");
            config_access(status,0,clean | 32'h80000000 | (parity<<24));
            config_access(status,1,32'h80000000,8);
            config_access(status,0,clean | (parity<<24));
            config_access(status,1,32'h01000000,8);
            config_access(status,0,clean);
        end
        config_access(12'h068,0,15);
        config_access(12'h068,1,0);
    endtask
    // A complete poisoned write still sets PCI parity when a request
    // field makes the TLP malformed. A missing Digest fails framing.
    task automatic request_parity;
        logic [11:0] status;
        logic [31:0] clean;
        status=ROOT ? 12'h01c : 12'h004;
        clean=ROOT ? 32'h01f1 : 32'h00100046;
        config_access(4,1,32'h46);
        if (ROOT) begin
            config_access(12'h03c,1,32'h10000);
            config_access(12'h07c,1,2); // Only Non-Fatal can signal the system.
        end
        for (int fault=0;fault<9;fault++) begin
            bit mixed;
            mixed=fault==8;
            config_access(12'h068,1,32'h000f000f);
            rx_tlp[127:0]=request_header(MWR,12'hffc,0,0,0,0,2,15,15);
            rx_tlp[96+:64]=64'habcdef1234567890;
            rx_tlp[T+:128]=request_header(ROOT ? IO_WR : CFG_WR,4,16'h0100,0,0,1,1,15,0);
            rx_tlp[T+12]=!mixed;
            rx_tlp[22]=mixed || fault%4!=0;
            rx_tlp[T+22]=rx_tlp[22];
            rx_tlp[23]=fault[0];
            rx_tlp[T+23]=rx_tlp[23];
            rx_dwords[21:0]=fault[1:0]==3 ? {11'd5,11'd6} : {11'd4,11'd5};
            accept_rx(mixed ? 3 : fault<4 ? 1 : 2,mixed ? 6 : 4);
            if (tx_valid!=={mixed,1'b0,!ROOT} || (!ROOT && tx_tlp[63:56]!==8'h33) ||
                (mixed && tx_tlp[2*T+53+:3]!==UR)) $fatal(1,"%m report %d",fault);
            @(negedge clk);
            if (mixed && !ROOT) begin
                if (tx_valid!==1 || tx_tlp[63:56]!==8'h31) $fatal(1,"lost independent poison");
                @(negedge clk);
            end
            if (tx_valid || system_error) $fatal(1,"extra report");
            config_access(12'h068,0,mixed ? 32'h0006000f : 32'h0004000f);
            config_access(status,0,clean | (mixed || fault[1] ? 32'h80000000 : 0));
            config_access(status,1,32'h80000000,8);
        end
    endtask
    // Keep one read live through framing and request-specific errors.
    task automatic cpl_parity;
        logic [95:0] reply;
        logic [11:0] status;
        logic [31:0] clean;
        status=ROOT ? 12'h01c : 12'h004;
        if (ROOT) begin
            config_access(12'h020,1,0);
            config_access(12'h07c,1,7);
        end
        operation=MRD;
        for (int parity=0;parity<2;parity++) begin
            config_access(4,1,ROOT ? 6 : 6 | (parity<<6));
            if (ROOT) config_access(12'h03c,1,parity<<16);
            clean=ROOT ? 32'h01f1 : 32'h00100006 | (parity<<6);
            req_valid=1; #1;
            if (!req_ready || req_error || tx_valid!==2) $fatal(1,"%m MRd");
            reply=completion_header(tx_tlp[T+:64],ROOT ? 16'h0100 : 0,SC,1,4,0);
            @(negedge clk); req_valid=0;
            for (int fault=0;fault<6;fault++) begin
                config_access(12'h068,1,32'h0004000f);
                rx_tlp[2*T+:160]={64'hdeadbeef12345678,reply};
                rx_tlp[2*T+22]=fault!=0;
                rx_dwords[32:22]=4;
                case (fault)
                    0,2: rx_tlp[2*T+12]=1; // TC mismatch, clean then poisoned
                    1: rx_tlp[2*T+23]=1;   // missing Digest
                    3: rx_tlp[2*T]=1;      // CplDLk for an ordinary read
                    4: rx_tlp[2*T+53+:3]=UR;
                    5: begin                // complete payload, too large for this read
                        rx_tlp[2*T+24+:8]=2;
                        rx_dwords[32:22]=5;
                    end
                endcase
                rx_tlp_valid=4; #1;
                if (!rx_ready[2] || errors!==4 || system_error!==ROOT) $fatal(1,"%m fatal only");
                @(negedge clk); rx_tlp_valid=0;
                if (rsp_valid || tx_valid!==3'(!ROOT) ||
                    (!ROOT && tx_tlp[127:0]!==message_header(bdf,0,8'h33))) $fatal(1,"%m ERR_FATAL");
                @(negedge clk);
                if (tx_valid || system_error || rsp_valid) $fatal(1,"%m extra report");
                config_access(12'h068,0,32'h0024000f);
                config_access(status,0,clean | (fault>=2 ? 32'h80000000 | (parity<<24) : 0));
                if (fault>=2 && fault<5) config_access(status,1,32'h81000000,8);
            end
            config_access(12'h068,1,32'h00040000,4);
            config_access(status,0,clean | 32'h80000000 | (parity<<24));
            rx_tlp[2*T+:128]={32'h12345678,reply};
            rx_dwords[32:22]=4;
            accept_rx(4,0);
            if (!rsp_valid || rsp_status!==SC || rsp_poisoned || rsp_data[31:0]!==32'h12345678)
                $fatal(1,"%m lost read");
            config_access(status,1,32'h81000000,8);
            config_access(status,0,clean);
            config_access(12'h068,0,15);
        end
    endtask
    // Tables 2-25 and F-1. VDM0 is unsupported. VDM1 is discarded only
    // for defined routes. PCI parity still records every poisoned MsgD.
    task automatic vdm_routes;
        logic [127:0] hdr;
        logic [31:0] ctl, cmd;
        logic ur, notify;
        if (ROOT) config_access(12'h07c,1,2);
        for (int mode=0;mode<3;mode++) begin
            ctl=mode==0 ? 2 : mode==1 ? 10 : 0;
            cmd=mode==2 ? 32'h100 : 0;
            for (int v=0;v<2;v++) for (int form=0;form<3;form++) for (int r=0;r<8;r++) begin
                config_access(12'h068,1,32'h000f0000 | ctl);
                config_access(4,1,32'hc0000000 | cmd);
                if (ROOT) config_access(12'h01c,1,32'h80000000,8);
                hdr=message_header(ROOT ? 16'h0100 : 0,r[2:0],v ? 8'h7f : 8'h7e);
                hdr[95:80]=16'h3412;
                if (r==2 && !ROOT) hdr[79:64]=16'h0001;
                hdr[6]=form!=0;
                hdr[24]=form!=0;
                hdr[22]=form==2;
                rx_tlp[159:0]={32'h12345678,hdr};
                rx_dwords[10:0]=form ? 5 : 4;
                ur=!v || r==1 || r>=5;
                notify=ur && mode!=0;
                rx_tlp_valid=1; #1;
                if (!rx_ready[0] || errors!==(ur ? 4'ha : 0) || system_error!==(ROOT && notify))
                    $fatal(1,"%m VDM%0d form=%0d route=%0d mode=%0d errors=%h sys=%b",v,form,r,mode,errors,system_error);
                @(negedge clk); rx_tlp_valid=0;
                if (tx_valid!==3'(!ROOT && notify) ||
                    (tx_valid[0] && tx_tlp[127:0]!==message_header(bdf,0,8'h31)))
                    $fatal(1,"%m VDM%0d form=%0d route=%0d mode=%0d TX=%b",v,form,r,mode,tx_valid);
                @(negedge clk);
                if (tx_valid || system_error) $fatal(1,"duplicate VDM report");
                config_access(12'h068,0,ctl | (ur ? 32'h000a0000 : 0));
                config_access(4,0,32'h00100000 | cmd | (mode==2 && ur ? 32'h40000000 : 0) |
                              (!ROOT && form==2 ? 32'h80000000 : 0));
                if (ROOT) config_access(12'h01c,0,32'h01f1 | (form==2 ? 32'h80000000 : 0));
                // Clear parity and Device Status independently on a poisoned UR.
                if (v && form==2 && r==7 && mode<2) begin
                    if (mode==0) config_access(12'h068,1,32'h000a0000,4);
                    else config_access(ROOT ? 12'h01c : 12'h004,1,32'h80000000,8);
                    config_access(12'h068,0,ctl | (mode==0 ? 0 : 32'h000a0000));
                    config_access(ROOT ? 12'h01c : 12'h004,0,
                                  (ROOT ? 32'h01f1 : 32'h00100000) | (mode==0 ? 32'h80000000 : 0));
                end
            end
        end
    endtask
    task automatic ep_errors;
        config_access(12'h068,1,32'h000f000f);
        rx_tlp[T+:128]=request_header(MRD,4096,0,0,0,0,1,15,0); rx_dwords[21:11]=3;
        accept_rx(2,0);
        if (tx_valid!==4 || tx_tlp[2*T+53+:3]!=UR) $fatal(1,"advisory UR");
        rx_tlp[2*T+:96]=completion_header(0,0,SC,1,4,0); rx_dwords[32:22]=4;
        accept_rx(4,0);
        if (tx_valid) $fatal(1,"advisory unexpected Completion");
        config_access(12'h068,0,15);
        // A CA, a posted UR and a separate receiver error share one clock.
        rx_tlp[T+:128]=request_header(MRD,0,0,0,0,0,1,15,0);
        accept_rx(2,0); @(negedge clk);
        mem_rsp_valid=1; mem_abort=1; correctable=1;
        rx_tlp[127:0]=message_header(0,0,8'h7e); rx_dwords[10:0]=4;
        accept_rx(1,4'hb); mem_rsp_valid=0; mem_abort=0; correctable=0;
        if (tx_valid!==5 || tx_tlp[63:56]!=8'h31 || tx_tlp[2*T+53+:3]!=CA)
            $fatal(1,"concurrent CA and posted UR");
        @(negedge clk);
        if (tx_valid!==1 || tx_tlp[63:56]!=8'h30) $fatal(1,"lost correctable report");
        @(negedge clk);
        config_access(12'h068,0,32'h000b000f);
        // A masked posted UR cannot suppress a poisoned configuration write.
        config_access(12'h068,1,32'h000f0002);
        rx_tlp[127:0]=request_header(MWR,8192,0,0,0,0,1,15,0);
        rx_tlp[T+:128]=request_header(CFG_WR,4,16'h0100,0,0,0,1,15,0);
        rx_tlp[T+22]=1; rx_dwords[21:11]=4;
        accept_rx(3,4'ha);
        if (tx_valid!==5 || tx_tlp[63:56]!=8'h31 || tx_tlp[2*T+53+:3]!=UR)
            $fatal(1,"poison hidden by UR mask");
        @(negedge clk);
        config_access(4,0,32'h88100046);
        config_access(12'h068,1,32'h000f0000);
    endtask
    // D3hot still reports received Requests. Independent link events
    // keep their status, with one deferred notification per severity.
    task automatic d3_reports;
        for (int merge=0;merge<2;merge++) begin
            config_access(12'h044,1,3);
            config_access(12'h068,1,32'h000f000f);
            tx_ready[0]=0;
            correctable=1; fatal_error=1;
            rx_tlp[127:0]=request_header(MWR,0,0,0,0,0,1,15,0);
            rx_dwords[10:0]=4; accept_rx(1,4'hf);
            correctable=0; fatal_error=0;
            config_access(12'h068,0,32'h000f000f);
            if (tx_valid!==1 || tx_tlp[63:56]!==8'h31)
                $fatal(1,"D3hot expected only UR report, saw %h",tx_tlp[63:56]);
            tx_ready[0]=1;
            @(negedge clk);
            if (|tx_valid) $fatal(1,"early link event in D3hot");
            // Another set of reports from packets can absorb both
            // saved Link events. Otherwise returning to D0 releases them.
            if (merge) begin
                correctable=2; fatal_error=2; @(negedge clk);
                correctable=0; fatal_error=0;
            end else config_access(12'h044,1,0);
            if (tx_valid!==1 || tx_tlp[63:56]!==8'h33) $fatal(1,"missing ERR_FATAL");
            @(negedge clk);
            if (tx_valid!==1 || tx_tlp[63:56]!==8'h30) $fatal(1,"missing ERR_COR");
            @(negedge clk);
            if (merge) config_access(12'h044,1,0);
            if (|tx_valid) $fatal(1,"duplicate D3hot report");
        end
        config_access(12'h068,1,32'h000f0000);
        $display("PASS D3hot: immediate UR, deferred link events and same-class merging");
    endtask
    // Base 5.0 Table 2-16. ST occupies byte 6 on writes and byte 7
    // on reads. Ignore PH and ST while preserving TC and RO/No Snoop.
    task automatic hints;
        localparam logic [63:0] A=ROOT ? 64'h7c : 64'h1_0000007c;
        localparam logic [15:0] SRC=ROOT ? 16'h0100 : 0;
        logic [127:0] h;
        if (!ROOT) config_access(12'h014,1,1);
        config_access(4,1,6);
        config_access(12'h068,1,0); // Disable local RO and No Snoop.
        h=request_header(MWR,A|3,0,SRC,0,8'hb5,1,4'ha,0);
        h[15:8]=8'h65; // TC6, IDO, TH
        rx_tlp[127:0]=h;
        rx_tlp[(ROOT ? 96 : 128)+:32]=32'hcade1234;
        rx_dwords[10:0]=ROOT ? 4 : 5;
        rx_tlp_valid=1; #1;
        if (dut.mem_p_valid!==1 || dut.mem_p_addr!==A || dut.mem_p_data[31:0]!==32'hcade1234 ||
            {dut.mem_p_last_be,dut.mem_p_first_be}!==8'h0a) $fatal(1,"%m write ST");
        accept_rx(1,0);

        h=request_header(MRD,A|3,0,SRC,0,8'hc7,2,4'h6,4'ha); // ST=A6h, implicit full BE
        h[15:8]=8'hed; // Tag[9:8]=11, TC6, IDO, TH
        h[21:20]=3;
        rx_tlp[T+:128]=h;
        rx_dwords[21:11]=ROOT ? 3 : 4;
        accept_rx(2,0);
        for (int i=0;i<2;i++) begin
            if (dut.mem_np_valid!==1 || dut.mem_np_addr!==A+4*i || dut.mem_np_len!==1 ||
                {dut.mem_np_last_be,dut.mem_np_first_be}!==8'h0f) $fatal(1,"%m read ST");
            @(negedge clk);
            mem_rsp_valid=1; mem_abort=i[0];
            @(negedge clk);
            mem_rsp_valid=0; mem_abort=0;
            if (tx_valid!==4 || tx_tlp[2*T+:96]!=={i ? 8'h00 : 8'h7c,8'hc7,swap16(SRC),
                i ? 16'h0480 : 16'h0800,swap16(bdf),i ? 32'h0030e80a : 32'h0130e84a})
                $fatal(1,"%m split Completion %h",tx_tlp[2*T+:96]);
            @(negedge clk);
        end
    endtask
    // Tables 7-13/14. HOST_TIMING covers the software delay entering D3hot.
    // Here the first beat after the D0 write Completion carries a BAR write.
    task automatic immediate_d0;
        localparam logic [63:0] BASE=64'h1_23456000;
        config_access(12'h040,0,ROOT ? 32'h48135001 : 32'h00135001);
        if (!ROOT) begin
            config_access(12'h010,1,BASE[31:0]);
            config_access(12'h014,1,BASE[63:32]);
            config_access(12'h054,1,32'hfee01000);
            config_access(12'h05c,1,32'h1234);
            config_access(12'h050,1,32'h10000);
        end
        config_access(4,1,6);
        config_access(12'h044,1,3,1);
        config_access(12'h044,0,11);
        if (dut.d3hot!==1'b1) $fatal(1,"%m failed to enter D3hot");
        if (!ROOT) begin
            irq_valid=1; #1;
            if ({irq_ready,tx_valid[0]}!==2'b00) $fatal(1,"MSI in D3hot");
            @(negedge clk);
            tx_ready[0]=0; // Hold the pending IRQ until the PMCSR Completion is accepted.
        end
        config_access(12'h044,1,0,1);
        if (dut.d3hot!==1'b0) $fatal(1,"%m late D0");
        if (!ROOT) begin
            rx_tlp[159:0]={32'habcdef01,request_header(MWR,BASE+4,0,0,0,0,1,15,0)};
            rx_dwords[10:0]=5; rx_tlp_valid=1; tx_ready[0]=1; #1;
            if ({rx_ready[0],dut.mem_p_valid}!==2'b11 || dut.mem_p_addr!==BASE+4 ||
                dut.mem_p_data[31:0]!==32'habcdef01 || errors!==0) $fatal(1,"first BAR write after D0");
            if ({irq_ready,tx_valid[0]}!==2'b11 || address_of(tx_tlp[127:0])!==64'hfee01000 ||
                tx_tlp[127:96]!==32'h1234) $fatal(1,"first MSI after D0");
            @(negedge clk); rx_tlp_valid=0; irq_valid=0;
        end
        config_access(4,0,32'h00100006);
        config_access(12'h044,0,8);
    endtask
    task automatic dma_and_msi;
        bit expect_msi;
        int written, interrupts;
        // A late interrupt must not displace an already offered write.
        tx_ready=0; req_valid=1;
        @(negedge clk); irq_valid=1;
        for (int i=0; i<40; i++) begin
            tx_ready[0]=i%5>=2;
            #1;
            if (tx_valid!=1 || req_error || req_ready!==(tx_ready[0] && !expect_msi) ||
                irq_ready!==(tx_ready[0] && expect_msi) ||
                address_of(tx_tlp[127:0])!==(expect_msi ? 64'hfee01000 : address) ||
                tx_tlp[127:96]!==(expect_msi ? 32'h1234 : 32'hfeedface))
                $fatal(1,"DMA and MSI arbitration cycle %0d ready=%b",i,{req_ready,irq_ready});
            if (tx_ready[0]) begin
                if (expect_msi) interrupts++; else written++;
                expect_msi=!expect_msi;
            end
            @(negedge clk);
            address=64'h10000+4*written;
        end
        req_valid=0; irq_valid=0; tx_ready=7;
        if (interrupts!=12 || written!=12) $fatal(1,"unfair Posted service");
    endtask
    task automatic message_priority;
        config_access(12'h068,1,32'h000f0001);
        tx_ready[0]=0; irq_valid=1;
        @(negedge clk); req_valid=1; correctable=1;
        @(negedge clk); correctable=0;
        // The stalled MSI owns the next ordinary Posted slot. A control
        // Message may go first without acknowledging either application.
        for (int i=0;i<3;i++) begin
            tx_ready[0]=i==2; #1;
            if (tx_valid!==1 || {irq_ready,req_ready}!==0 ||
                tx_tlp[127:0]!==message_header(bdf,0,8'h30)) $fatal(1,"Message priority");
            @(negedge clk);
        end
        if ({irq_ready,req_ready}!==2'b10 || address_of(tx_tlp[127:0])!==64'hfee01000)
            $fatal(1,"lost stalled MSI");
        @(negedge clk); irq_valid=0; #1;
        if (!req_ready || address_of(tx_tlp[127:0])!==address) $fatal(1,"lost waiting DMA");
        @(negedge clk); req_valid=0;
        config_access(12'h068,1,32'h000f0000);
    endtask
    task automatic posted_masks;
        bit legal;
        int written;
        // Each transfer ends with an accepted MSI, so the next valid
        // DMA wins the first opportunity. Invalid DMA must not take it.
        @(negedge clk);
        irq_valid=1;
        for (int kind=0;kind<9;kind++) begin
            address=64'h10000;
            case (kind)
                0: words=1;
                1: words=2;
                2: begin words=2; address+=4; end
                3: words=3;
                4: words=32;
                5: words=33;
                6: begin words=2; address+=4092; end
                7: begin words=1; address++; end
                8: words=0;
            endcase
            for (int be=0;be<256;be++) begin
                {last_be,first_be}=8'(be);
                case (kind)
                    0: legal=last_be==0;
                    1: legal=first_be!=0 && last_be!=0;
                    2,3,4: legal=(first_be==8 || first_be==12 || first_be==14 || first_be==15) &&
                                 (last_be==1 || last_be==3 || last_be==7 || last_be==15);
                    default: legal=0;
                endcase
                req_valid=1; #1;
                if (!req_ready || req_error!==!legal || irq_ready!==!legal || tx_valid!==1)
                    $fatal(1,"Posted arbitration case=%0d BE=%h",kind,8'(be));
                if (legal) begin
                    if (address_of(tx_tlp[127:0])!==address || tx_tlp[63:56]!==8'(be) ||
                        tx_tlp[31:24]!==words[7:0] || tx_tlp[127:96]!==32'hfeedface)
                        $fatal(1,"DMA header case=%0d BE=%h",kind,8'(be));
                    written++;
                    @(negedge clk); req_valid=0; #1;
                end
                if (!irq_ready || tx_valid!==1 || address_of(tx_tlp[127:0])!==64'hfee01000 ||
                    tx_tlp[63:56]!==8'h0f || tx_tlp[127:96]!==32'h1234) $fatal(1,"MSI displaced");
                @(negedge clk);
            end
        end
        req_valid=0; irq_valid=0; words=1; first_be=15; last_be=0;
        if (written!=289) $fatal(1,"legal DMA count %0d",written);
        $display("PASS 2304 Posted offers with MSI: 289 legal and 2015 rejected DMA writes");
    endtask
    task automatic rp_errors;
        logic [127:0] sent;
        config_access(12'h018,1,32'h00010100);
        config_access(12'h020,1,0);
        config_access(12'h068,1,32'h000f000f);
        for (int i=0;i<2;i++) begin
            operation=i ? MRD : CFG_RD; req_valid=1; address=0; #1;
            if (!req_ready || req_error) $fatal(1,"request rejected");
            sent=tx_tlp[T+:128]; @(negedge clk); req_valid=0;
            if (i) begin
                // A late Memory Read response matches the Tag but not
                // the position. It must neither signal fatal nor retire.
                rx_tlp[2*T+:128]={32'hdeadbeef,completion_header(sent[63:0],16'h0100,SC,1,4,4)};
                rx_dwords[32:22]=4;
                accept_rx(4,0);
                if (rsp_valid || system_error || !dut.transactions_pending) $fatal(1,"late read retired");
            end
            rx_tlp[2*T+:128]={32'h13572468,completion_header(sent[63:0],16'h0100,i ? SC : CA,i,4,0)};
            rx_tlp[2*T+22]=i; rx_dwords[32:22]=i+3;
            accept_rx(4,0);
            if (!rsp_valid || rsp_poisoned!==i[0] || rsp_status!==(i ? SC : CA) ||
                rsp_data[31:0]!==(i ? 32'h13572468 : 32'hffffffff) || system_error)
                $fatal(1,"RP CA or forwarded poison");
            @(negedge clk);
        end
        config_access(12'h068,0,15);
        config_access(12'h01c,0,32'h910001f1);
        config_access(12'h068,1,0); operation=MWR;
    endtask
    task automatic ep_messages;
        logic [127:0] pkt;
        rx_dwords[10:0]=4;
        for (int i=0;i<2;i++) begin
            pkt=message_header(0,i ? 3 : 4,i ? 0 : 8'h14);
            rx_tlp[127:0]=pkt; accept_rx(1,0);
            rx_tlp[12]=1; accept_rx(1,4);
        end
        rx_tlp[127:0]=message_header(0,4,8'h48); rx_tlp[14:12]=7; accept_rx(1,0);
        rx_tlp[127:0]=message_header(0,2,8'h7f); rx_tlp[14:12]=6; accept_rx(1,0);
        rx_tlp[127:0]=message_header(0,5,8'h30); accept_rx(1,4'ha);
        rx_tlp[14:12]=2; accept_rx(1,4);
        rx_tlp[127:0]=message_header(0,4,8'h20); rx_tlp[14:12]=3; accept_rx(1,4);
        rx_tlp[127:0]=message_header(0,0,8'h18); rx_tlp[14:12]=1; accept_rx(1,4);
        pkt=message_header(0,4,8'h50); pkt[6]=1; pkt[31:24]=1;
        rx_dwords[10:0]=5; rx_tlp[159:0]={32'hfffffe5a,pkt};
        accept_rx(1,0);
        if (dut.slot_power!==10'h25a) $fatal(1,"power limit");
        rx_tlp[22]=1; rx_tlp[159:128]=0; accept_rx(1,2);
        if (dut.slot_power!==10'h25a) $fatal(1,"poisoned slot power");
        rx_tlp[22]=0; rx_tlp[12]=1; accept_rx(1,4);
        if (dut.slot_power!==10'h25a) $fatal(1,"invalid TC slot power");
    endtask
    task automatic local_write;
        if (!root_msi_write || root_irq || root_msi_address!==64'h1_fee01234 ||
            root_msi_data!==32'h00000abc || tx_valid[0])
            $fatal(1,"root MSI strobe, address or routing");
        @(negedge clk);
        if (root_msi_write) $fatal(1,"level triggered MSI");
    endtask
    task automatic ep_training_error;
        // Abandon the first attempt. Each error is followed by a
        // clean reconnection, once before and once after DL_Up.
        config_access(4,1,6);
        config_access(12'h068,1,32'h2811);
        for (int pass=0;pass<4;pass++) begin
            connected=0; phy_ready=0; training_state=pcie_pkg::DET_QUIET;
            @(negedge clk);
            training_state=pcie_pkg::CFG_WIDTH_START;
            correctable=!pass[0];
            @(negedge clk); correctable=0;
            if (pass==0) continue;
            training_state=pcie_pkg::CFG_IDLE; phy_ready=1;
            @(negedge clk); training_state=pcie_pkg::L0;
            repeat(3) @(negedge clk);
            if (|tx_valid || |rx_ready || bdf!=0) $fatal(1,"EP traffic before DL_Up");
            connected=1; phy_ready=0; #1;
            if (tx_valid[0]) $fatal(1,"stale ERR_COR after link loss");
            config_access(4,0,32'h00100000);
            config_access(12'h068,0,pass==2 ? 32'h12810 : 32'h2810);
        end
    endtask
    task automatic rp_interrupts;
        post(message_header(16'h0100,0,8'h18));
        if (!root_irq || root_msi_write) $fatal(1,"missing port INTA");
        config_access(4,1,32'h446);
        if (root_irq) $fatal(1,"Interrupt Disable");
        config_access(4,0,32'h00180446);
        post(message_header(16'h0100,4,8'h20));
        if (!root_irq || intx!=1) $fatal(1,"masked forwarded INTx");
        post(message_header(16'h0100,4,8'h24));
        config_access(12'h054,1,32'hfee01234); config_access(12'h058,1,1);
        config_access(12'h05c,1,32'habc); config_access(12'h050,1,32'h10000);
        local_write();
        config_access(4,0,32'h00100446);
        post(message_header(16'h0200,0,8'h18));
        if (root_msi_write) $fatal(1,"premature queued PME");
        config_access(12'h080,1,32'h10000); local_write();
        config_access(12'h080,0,32'h10200);
        // A new source must get its edge while PME remains active.
        config_access(12'h070,1,32'hc00);
        bw_event=1; @(negedge clk); bw_event=0; local_write();
        bw_event=2; @(negedge clk); bw_event=0; local_write();
        config_access(12'h124,1,2);
        eq_event=1; @(negedge clk); eq_event=0; local_write();
        eq_event=4; @(negedge clk); eq_event=0; local_write();
        config_access(12'h078,1,32'h1000); local_write();
        config_access(12'h078,1,32'h01001000);
        connected=0; tx_ready=0;
        @(negedge clk); local_write();
        config_access(12'h078,1,32'h01001000);
        connected=1; tx_ready=7;
        @(negedge clk); local_write();
        config_access(12'h078,1,32'h01000000);
        config_access(12'h070,1,32'hc0000000);
        config_access(12'h124,1,0); config_access(12'h080,1,32'h10000);
        config_access(12'h050,1,0); config_access(4,1,32'h46);
        if (root_msi_write || root_irq) $fatal(1,"root interrupt persisted");
    endtask
    task automatic events;
        logic [127:0] h;
        if (!ROOT) ep_training_error();
        // Use Configuration TLPs on the EP and local CSR writes on the RP.
        for (int i=0;i<16;i++) begin
            config_access(12'h00c,1,32'hffffffff,1);
            config_access(12'h00c,1,i,i[3:0]);
            config_access(12'h00c,0,(ROOT ? 32'h10000 : 0) | (i[0] ? i : 255));
        end
        stray_poison();
        config_access(4,1,32'h46);
        h=request_header(MWR,0,0,0,0,0,1,15,0); h[22]=1;
        post(h);
        if (ROOT) begin
            config_access(12'h01c,0,32'h800001f1);
            config_access(12'h03c,1,32'h10000);
            config_access(12'h03c,0,32'h10100);
            config_access(12'h07c,1,15);
            rp_interrupts();
            rp_errors();
            post(message_header(16'h0100,4,8'h22));
            if (intx!==4 || !root_irq) $fatal(1,"assert INTC");
            post(message_header(16'h0100,4,8'h26));
            if (intx || root_irq) $fatal(1,"deassert INTC");
            post(message_header(16'h100,0,8'h18));
            post(message_header(16'h200,0,8'h18));
            post(message_header(16'h400,0,8'h18));
            if (!root_irq) $fatal(1,"PME overflow lost interrupt");
            config_access(12'h080,0,32'h30100);
            // A clear frees one slot on the same edge as the next PME.
            rx_tlp[127:0]=message_header(16'h300,0,8'h18); rx_tlp_valid=1;
            #1; if (!rx_ready[0]) $fatal(1,"blocked PME");
            config_access(12'h080,1,32'h10000);
            rx_tlp_valid=0;
            config_access(12'h080,0,32'h30200);
            config_access(12'h080,1,32'h10000);
            config_access(12'h080,0,32'h10300);
            config_access(12'h080,1,32'h10000);
            if (root_irq) $fatal(1,"PME IRQ remained");
            config_access(12'h040,0,32'h48135001);
            config_access(12'h044,1,256); config_access(12'h044,0,264);
            correctable=1;
            #1; if (system_error) $fatal(1,"unmasked local report");
            config_access(12'h068,1,1);
            #1; if (!system_error) $fatal(1,"local report");
            correctable=0;
            config_access(12'h068,1,32'h000f0004);
            rx_tlp[127:0]=message_header(16'h0100,0,8'h33); rx_tlp_valid=1;
            #1; if (system_error) $fatal(1,"bridge forwarded without permission");
            config_access(12'h03c,1,32'h30000);
            #1; if (!system_error) $fatal(1,"fatal report");
            config_access(12'h068,1,0);
            #1; if (system_error) $fatal(1,"primary report gate");
            config_access(4,1,32'h147);
            #1; if (!system_error) $fatal(1,"SERR override");
            @(negedge clk); rx_tlp_valid=0;
            config_access(4,0,32'h40100147);
            config_access(12'h068,0,0);
            config_access(4,1,32'h40000147);
            config_access(4,0,32'h00100147);
            config_access(12'h01c,1,32'h00001010);
            config_access(12'h03c,1,32'h70000);
            tx_ready=0; operation=IO_RD; req_valid=1; address=64'h1100;
            #1; if (!req_error || |tx_valid) $fatal(1,"ISA alias");
            address=64'h1400;
            #1; if (req_error || !tx_valid[1]) $fatal(1,"ISA forwarding");
            operation=MWR; address=0; tx_ready=7; aspm_reject=1; #1;
            if (req_ready || req_error || tx_valid!=1 || tx_tlp[127:0]!==message_header(0,4,8'h14))
                $fatal(1,"ASPM rejection consumed pending write");
            @(negedge clk); aspm_reject=0; #1;
            if (!req_ready || req_error || tx_tlp[127:96]!==32'hfeedface) $fatal(1,"lost write");
            @(negedge clk); req_valid=0;
            outstanding=1; turn_off=1;
            repeat(3) @(negedge clk);
            if (|tx_valid) $fatal(1,"TurnOff sent before drain");
            turn_off=0; outstanding=0; #1;
            if (!tx_valid[0] || tx_tlp[127:0]!=message_header(0,3,8'h19)) $fatal(1,"TurnOff");
            @(negedge clk);
            post(message_header(16'h0100,5,8'h1b));
        end else begin
            config_access(4,0,32'h80100046);
            ep_errors();
            d3_reports();
            ep_messages();
            config_access(12'h054,1,32'hfee01000);
            config_access(12'h05c,1,32'h1234);
            config_access(12'h050,1,32'h10000);
            dma_and_msi();
            message_priority();
            posted_masks();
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
    endtask
    initial begin
        done=0; repeat(2) @(negedge clk); rst_n=1;
        if (BDF_LIVE) live_bdf();
        else if (CFG_ZERO) cfg_zero();
        else if (HINTS) hints();
        else if (D0_READY) immediate_d0();
        else if (REQ_PARITY) request_parity();
        else if (CPL_PARITY) cpl_parity();
        else if (VDM) vdm_routes();
        else events();
        done=1;
    end
endmodule
module tb_tl #(parameter bit VDM=0, CPL_PARITY=0, REQ_PARITY=0, D0_READY=0, HINTS=0, CFG_ZERO=0, BDF_LIVE=0);
    bit clk;
    always #5 clk=!clk;
    wire [1:0] done;
    tl_events #(0,VDM,CPL_PARITY,REQ_PARITY,D0_READY,HINTS,CFG_ZERO,BDF_LIVE) ep(clk,done[0]);
    if (CFG_ZERO || BDF_LIVE) assign done[1]=1'b1;
    else tl_events #(1,VDM,CPL_PARITY,REQ_PARITY,D0_READY,HINTS) rp(clk,done[1]);
    initial begin
        wait(&done);
        if (BDF_LIVE) $display("PASS EP live BDF recapture, crossed ID discard and two reads completed in reverse order");
        else if (CFG_ZERO) $display("PASS EP zero-byte CfgWr0: BDF capture, RW and RW1C, absent Function, poison and Last BE");
        else if (HINTS) $display("PASS EP and RP: steering tags, byte enables, split SC and CA attributes");
        else if (D0_READY) $display("PASS first beat after D0: EP BAR write and MSI, RP Command read");
        else if (REQ_PARITY) $display("PASS EP and RP: 18 write cases, PCI parity and independent error reporting");
        else if (CPL_PARITY) $display("PASS EP and RP: 24 Completion faults, poison parity, fatal reports and live reads");
        else if (VDM) $display("PASS EP and RP: 288 VDM cases, parity and Device Status cleared independently");
        else $display("PASS TL events: PCI parity on discarded Completions, advisory errors, simultaneous faults, poison, MSI, INTx, PME, SERR, ISA and TurnOff");
        $finish;
    end
    initial #32000 $fatal(1,"TL event timeout");
endmodule
