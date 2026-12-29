module cfg_scenario #(parameter bit ROOT=0, parameter int N=16, MAX_GEN=5, MPS_CODE=1)
    (input logic clk, output logic done);
    import pcie_pkg::*;
    localparam bit NOTIFY=ROOT && (N>1 || MAX_GEN>1);
    localparam logic [31:0] LINK_CAP=32'h00407000 | (ROOT ? 32'h100000 : 0) |
                                     (NOTIFY ? 32'h200000 : 0) | (N<<4) | MAX_GEN;
    bit rst_n, write, hot_reset, dl_active=1, dl_up=1;
    bit [1:0] bw_event;
    wire bw_irq, root_msi_write;
    bit [11:0] addr;
    bit [3:0] be, errors;
    bit [31:0] wdata;
    bit [N-1:0] parity_error;
    logic [5:0] state;
    wire [31:0] rdata;
    wire [15:0] bdf, msi_data;
    wire [63:0] bar0, msi_address;
    wire [2:0] mps, mrrs, target_speed;
    wire [7:0] secondary_bus, subordinate_bus;
    wire [31:0] mem_window;
    wire bus_master, memory_enable, msi_enable, d3hot, retrain, bridge_reset;
    wire [N*16-1:0] margin_control;
    pcie_config #(.ROOT_PORT(ROOT),.LANES(N),.MAX_GEN(MAX_GEN),.MAX_PAYLOAD(128<<MPS_CODE)) cfg(
        .clk,.rst_n,.state,.write,.addr,.be,.wdata,.hot_reset,.target_id(16'h4200),.rdata,
        .gen(3'(MAX_GEN)),.link_width(5'(N)),.link_up(1'b1),.dl_up,.dl_active,
        .tx_precode(1'b0),.eq_status(12'hfff),.retimers(2'b11),.lane_error({N{1'b0}}),
        .eq_event(3'd0),.enhanced_rx(2'd0),.bw_event,.legacy_irq(bw_irq),.root_msi_write,.gen2_deemphasis(1'b0),
        .parity_error,.trained_presets({N{15'h0444}}),.feature_valid(1'b1),
        .first_parity_error({N{1'b0}}),.second_parity_error({N{1'b0}}),
        .transactions_pending(1'b0),.remote_features(23'd1),.errors,.margin_status({N{16'h1809}}),
        .slot_power(10'b0),.margin_control,.bdf,.bar0,.bus_master,.memory_enable,.msi_enable,
        .rx_poison(1'b0),.rx_poison_cpl(1'b0),.signaled_ca(1'b0),.received_ca(1'b0),.received_ur(1'b0),
        .sent_serr(1'b0),.pme(1'b0),.pme_id(16'b0),.remote_errors(3'b0),.report(3'b0),
        .msi_address,.msi_data,.d3hot,.mps,.mrrs,.target_speed,.retrain,
        .secondary_bus,.subordinate_bus,.mem_window,.bridge_reset);

    task automatic read_check(input logic [11:0] a, input logic [31:0] expected, mask);
        addr=a; #1;
        if ((rdata&mask)!==(expected&mask)) $fatal(1,"%m reg %h: %h expected %h mask %h",a,rdata,expected,mask);
    endtask
    task automatic wr(input logic [11:0] a, input logic [31:0] v, input logic [3:0] e);
        @(negedge clk); addr=a; wdata=v; be=e; write=1;
        @(negedge clk); write=0;
    endtask
    initial begin
        int pos, total;
        done=0; state=L0;
        repeat (2) @(negedge clk);
        rst_n=1;
        @(negedge clk);
        read_check(0,32'h00051234,'1);
        wr(0,0,15);
        read_check(0,32'h00051234,'1);
        // The low byte is writable for legacy software, while Latency
        // Timer, Header Type and unsupported BIST must remain fixed.
        read_check(12'h00c,ROOT ? 32'h10000 : 0,'1);
        wr(12'h00c,32'hffffff40,15);
        read_check(12'h00c,ROOT ? 32'h10040 : 32'h40,'1);
        wr(12'h00c,0,14);
        read_check(12'h00c,ROOT ? 32'h10040 : 32'h40,'1);
        wr(12'h00c,32'h10,1);
        read_check(12'h034,32'h40,'1);
        pos=rdata[7:0]; total=0;
        while (pos!=0 && total<6) begin
            read_check(pos,total==0 ? 1 : total==1 ? 5 : 16,255);
            pos=rdata[15:8]; total++;
        end
        if (pos || total!=3) $fatal(1,"%m broken capability list");
        // Verify both the IDs and the links past unsupported generations.
        read_check(12'h100,MAX_GEN>=3 ? 32'h12010025 : 32'h00010025,'1);
        read_check(12'h120,MAX_GEN>=4 ? 32'h16010019 : MAX_GEN==3 ? 32'h00010019 : 0,'1);
        read_check(12'h160,MAX_GEN==5 ? 32'h1a010026 : MAX_GEN==4 ? 32'h1e010026 : 0,'1);
        read_check(12'h1a0,MAX_GEN==5 ? 32'h1e01002a : 0,'1);
        read_check(12'h1e0,MAX_GEN>=4 ? 32'h00010027 : 0,'1);
        read_check(12'h060,ROOT ? 32'h00420010 : 32'h00020010,'1);
        read_check(12'h064,MPS_CODE,7);
        read_check(12'h06c,LINK_CAP,'1);
        read_check(12'h070,((MAX_GEN+(N<<4))<<16) | (ROOT ? 32'h30000008 : 32'h10000000),'1);
        // L0s is unsupported. Keep the legacy latency hint read-only.
        for (int i=0;i<2;i++) begin
            wr(12'h06c,i ? '1 : 0,15);
            read_check(12'h06c,LINK_CAP,'1);
            wr(12'h070,i ? 3 : 32'h43,1);
            read_check(12'h070,i ? 32'h10000000 : 32'h10000040,32'h10000043);
        end
        read_check(12'h084,ROOT ? 32'h00110000 : 32'h00110010,'1);
        read_check(12'h08c,((2<<MAX_GEN)-2) | (MAX_GEN>=4 ? 32'h1800000 : 0),'1);
        read_check(12'h090,MAX_GEN,15);
        for (int target=1;target<=MAX_GEN;target++) begin
            wr(12'h090,target,1);
            read_check(12'h090,target | (ROOT && MAX_GEN>1 ? 64 : 0),255);
        end
        if (ROOT) begin
            wr(12'h018,32'h004b4200,7);
            wr(12'h020,32'h9fff8fff,15);
            if (secondary_bus!=8'h42 || subordinate_bus!=8'h4b || mem_window!=32'h9ff08ff0)
                $fatal(1,"%m bridge windows");
            wr(12'h03c,32'h00400000,4);
            if (!bridge_reset) $fatal(1,"%m secondary reset");
            wr(12'h03c,0,4);
            wr(12'h070,32'hc00,2);
            read_check(12'h070,NOTIFY ? 32'hc00 : 0,32'hc00);
            dl_up=0; dl_active=0; bw_event=3; @(negedge clk);
            dl_up=1; dl_active=1; bw_event=0;
            read_check(12'h070,0,32'hc0000000);
            if (bw_irq) $fatal(1,"initial speed change reported");
            bw_event=2; @(negedge clk); bw_event=0;
            read_check(12'h070,NOTIFY ? 32'h80000000 : 0,32'hc0000000);
            if (bw_irq!==NOTIFY) $fatal(1,"%m autonomous IRQ");
            wr(12'h070,32'h80000000,8);
            if (bw_irq) $fatal(1,"autonomous IRQ remained");
            bw_event=1; @(negedge clk); bw_event=0;
            read_check(12'h070,NOTIFY ? 32'h40000000 : 0,32'hc0000000);
            wr(12'h070,32'h40000000,8);
            if (bw_irq) $fatal(1,"managed IRQ remained");
        end else begin
            wr(12'h010,'1,15); wr(12'h014,'1,15);
            read_check(12'h010,32'hfffff00c,'1);
            read_check(12'h014,'1,'1);
            wr(12'h010,32'h9000fabc,15); wr(12'h014,1,15);
            if (bar0!==64'h000000019000f000 || bdf!==16'h4200) $fatal(1,"%m BAR programming");
        end
        wr(4,6,1);
        if (!bus_master || !memory_enable) $fatal(1,"%m command");
        wr(12'h054,32'hfee00003,15); wr(12'h058,2,15);
        wr(12'h05c,32'h1245,3); wr(12'h050,32'h10000,4);
        if (!msi_enable || msi_address!==64'h00000002fee00000 || msi_data!=16'h1245)
            $fatal(1,"%m MSI");
        read_check(12'h050,32'h00816005,'1);
        for (int code=0;code<=MPS_CODE;code++) begin
            wr(12'h068,32'h3000 | (code<<5),3);
            if (mps!==3'(code) || mrrs!==3) $fatal(1,"%m MPS/MRRS");
        end
        errors=4'hf; @(negedge clk); errors=0;
        wr(12'h068,32'h00050000,4);
        read_check(12'h068,32'h000a3000 | (MPS_CODE<<5),32'h000fffff);
        wr(12'h044,3,1);
        if (!d3hot || bus_master || memory_enable) $fatal(1,"%m D3hot");
        wr(12'h044,0,1);
        if (d3hot || !bus_master) $fatal(1,"%m D0");
        read_check(12'h00c,ROOT ? 32'h10010 : 32'h10,'1);
        if (MAX_GEN>=4) begin
            parity_error='1; @(negedge clk); parity_error=0;
            read_check(12'h170,(1<<N)-1,'1);
            read_check(12'h128,0,'1);
            wr(12'h170,1,1);
            read_check(12'h170,(1<<N)-2,'1);
            wr(12'h1e8,32'h00ff,1);
            read_check(12'h1e8,32'h18099c7f,'1);
            dl_active=0;
            @(negedge clk);
            read_check(12'h1e8,32'h18099c38,'1);
            dl_active=1;
        end
        if (MAX_GEN==5) begin
            read_check(12'h1a4,32'h101,'1);
            wr(12'h1a8,1,1);
            read_check(12'h1a8,1,'1);
        end
        // A request merged with Recovery must be forgotten on DL_Down.
        // DIRECT_EXIT is still finishing the Recovery.Idle data stream.
        state=RC_LOCK;
        wr(12'h070,32'h420,3);
        state=DIRECT_EXIT;
        read_check(12'h06c,LINK_CAP,'1);
        read_check(12'h070,ROOT ? 32'h08000000 : 0,32'hc8000020);
        if (retrain) $fatal(1,"queued extra retrain in Recovery");
        state=HOT_RESET; dl_up=0; dl_active=0; @(negedge clk);
        dl_up=1; dl_active=1; state=L0;
        read_check(12'h070,0,32'hc8000020);
        if (root_msi_write) $fatal(1,"retrain MSI after link loss");
        @(negedge clk);
        state=CFG_LANE_WAIT;
        wr(12'h070,32'h463,3);
        state=CFG_IDLE;
        read_check(12'h070,ROOT ? 32'h18000040 : 32'h10000040,32'hd8000063);
        @(negedge clk); state=L0;
        read_check(12'h070,NOTIFY ? 32'h50000040 : 32'h10000040,32'hd8000063);
        read_check(12'h06c,LINK_CAP,'1);
        if (root_msi_write!==NOTIFY || retrain) $fatal(1,"management MSI at L0");
        @(negedge clk);
        if (root_msi_write) $fatal(1,"duplicate management MSI");
        wr(12'h070,32'h40000000,8);
        read_check(12'h070,32'h10000040,32'hd8000063);
        wr(12'h090,1,1);
        wr(12'h070,32'h20,1);
        if (retrain!==ROOT || target_speed!=1) $fatal(1,"%m retrain request");
        @(negedge clk);
        if (retrain) $fatal(1,"%m retrain persisted");
        hot_reset=1;
        @(negedge clk);
        if (bus_master || memory_enable || msi_enable || |bar0 || target_speed!=1)
            $fatal(1,"%m reset classes");
        read_check(12'h00c,ROOT ? 32'h10000 : 0,'1);
        done=1;
    end
endmodule
module tb_config;
    bit clk;
    always #10 clk=!clk;
    wire [2*5*5*6-1:0] done;
    for (genvar role=0;role<2;role++)
        for (genvar gen=1;gen<=5;gen++)
            for (genvar width=0;width<5;width++)
                for (genvar mps=0;mps<6;mps++) begin : profile
                    localparam int I=((role*5+gen-1)*5+width)*6+mps;
                    cfg_scenario #(.ROOT(role==1),.N(1<<width),.MAX_GEN(gen),.MPS_CODE(mps)) test(clk,done[I]);
                end
    initial begin
        wait(&done);
        $display("PASS 300 configurations: roles, speeds, widths, MPS, capability links, MSI, W1C and reset");
        $finish;
    end
    initial #5000 $fatal(1,"configuration timeout");
endmodule
