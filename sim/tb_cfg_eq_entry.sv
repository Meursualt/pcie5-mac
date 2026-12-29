// Software observes a same-speed re-equalization on a narrowed x4 port.
module cfg_eq_entry #(parameter bit ROOT=0, MSI=0, parameter int G=5)
    (input logic clk, output bit done);
    import pcie_pkg::*;
    localparam logic [11:0] STATUS=G==5 ? 12'h1ac : 12'h16c;
    localparam logic [31:0] PRECODE=G==5 ? 32'h300 : 0;
    bit rst_n, write;
    bit [3:0] be;
    bit [11:0] addr, eq_status;
    bit [31:0] wdata;
    bit [5:0] state=L0;
    bit [2:0] eq_event;
    wire [31:0] rdata;
    wire force_eq, legacy_irq, root_msi_write, retrain;
    int msi_count=0;
    always @(posedge clk) if (root_msi_write) msi_count<=msi_count+1;
    pcie_config #(.ROOT_PORT(ROOT),.LANES(4),.MAX_GEN(G),.REQUEST_PRECODE(G==5)) dut(
        .clk,.rst_n,.hot_reset(1'b0),.write,.addr,.be,.wdata,.rdata,.state,.gen(3'(G)),
        .link_width(5'd2),.link_up(1'b1),.dl_active(1'b1),.dl_up(1'b1),.tx_precode(G==5),
        .eq_status,.eq_event,.enhanced_rx(2'b0),.bw_event(2'b0),.gen2_deemphasis(1'b0),
        .retimers(2'b11),.pme(1'b0),.force_eq,.legacy_irq,.root_msi_write,.retrain);

    task automatic check(input logic [11:0] reg_addr, input logic [31:0] value);
        addr=reg_addr; #1;
        if (rdata!==value) $fatal(1,"%m %h read %h expected %h",addr,rdata,value);
    endtask
    task automatic wr(input logic [11:0] reg_addr, input logic [31:0] value, input logic [3:0] enables);
        addr=reg_addr; wdata=value; be=enables; write=1;
        @(negedge clk); write=0;
    endtask
    initial begin
        repeat(2) @(negedge clk);
        rst_n=1;
        @(negedge clk);
        check(12'h070,(ROOT ? 32'h30200008 : 32'h10200000) | (G<<16));
        if (MSI) wr(12'h050,32'h10000,4);
        for (int pass=0;pass<2;pass++) begin
            bit arm_next, other_eq;
            arm_next=MSI && pass==1;
            other_eq=!MSI && pass==1;
            eq_status[4*(G-3)+:4]=4'hf;
            wr(12'h124,3,1);
            eq_event=(3'b001<<(G-3)) | 3'(other_eq);
            @(negedge clk); eq_event=0;
            check(STATUS,PRECODE | 31);
            if (force_eq!==ROOT || legacy_irq!==(ROOT && !MSI) || root_msi_write!==MSI)
                $fatal(1,"%m EQ command or IRQ");
            wr(12'h070,32'h20,1);
            if (retrain!==ROOT) $fatal(1,"%m retrain");
            @(negedge clk); state=RC_LOCK;
            // The LTSSM enters the first phase on this edge. Its hardware
            // clear consumes even a command written on the entry edge.
            if (MSI && pass==0) begin addr=12'h124; wdata=3; be=1; write=1; end
            @(posedge clk); state<=ROOT ? EQ1 : EQ0;
            eq_status[4*(G-3)+:4]<=0;
            @(negedge clk); write=0;
            check(STATUS,PRECODE);
            check(12'h124,ROOT ? 2 : 0);
            if (force_eq || legacy_irq!==(ROOT && other_eq)) $fatal(1,"%m stale command or IRQ");
            // Let the entry mask expire without a write in the first MSI round.
            // In the second, byte 0 arms a new command on this later edge.
            if (MSI && pass==0) @(negedge clk);
            else wr(12'h124,3,arm_next ? 4'h1 : pass==0 ? 4'he : 4'h0);
            check(12'h124,arm_next ? 3 : ROOT ? 2 : 0);
            check(STATUS,PRECODE);
            check(12'h090,(other_eq ? 32'he00000 : 32'hc00000) | (ROOT ? 64 : 0) | G);
            if (other_eq) wr(12'h090,32'h200000,4);
            state=EQ2; eq_status[4*(G-3)+1]=1;
            check(STATUS,PRECODE | 2);
            if (force_eq!==arm_next || legacy_irq || root_msi_write) $fatal(1,"%m command or IRQ in EQ2");
            @(negedge clk); state=EQ3; eq_status[4*(G-3)+2]=1;
            @(negedge clk); state=RC_LOCK; eq_status[4*(G-3)+:4]=4'hf;
            check(STATUS,PRECODE | 15);
            @(negedge clk); state=RC_IDLE;
            @(negedge clk); state=L0;
            check(12'h070,(ROOT ? 32'h70200008 : 32'h10200000) | (G<<16));
            wr(12'h070,32'h40000000,8);
            if (force_eq!==arm_next || (MSI && msi_count!==pass+1))
                $fatal(1,"%m command or MSI count after retrain");
        end
        done=1;
    end
endmodule

module tb_cfg_eq_entry;
    bit clk;
    always #10 clk=!clk;
    wire [5:0] done;
    for (genvar i=0;i<6;i++)
        cfg_eq_entry #(.ROOT(i>=2),.MSI(i>=4),.G(4+i%2)) scenario(clk,done[i]);
    initial begin
        wait (&done);
        $display("PASS Gen4/5 EP/RP x4 to x2: EQ entry, per-rate IRQ, MSI, byte enables and retrain completion");
        $finish;
    end
    initial #2000 $fatal(1,"EQ scenario timed out");
endmodule
