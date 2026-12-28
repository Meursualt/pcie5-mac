// Base 5.0 7.5.3.7-8. L1 exit returns to L0 before the Root Port
// can launch a directed, same-rate equalization from that L0.
module tb_retrain_wake;
    import pcie_pkg::*;
    bit clk, rst_n, write;
    bit [5:0] state=L0;
    bit [11:0] addr;
    bit [31:0] wdata;
    bit [3:0] be;
    wire [31:0] rdata;
    wire retrain, force_eq, legacy_irq, root_msi_write;
    always #5 clk=!clk;

    pcie_config #(.ROOT_PORT(1),.LANES(1)) cfg(
        .clk,.rst_n,.hot_reset(1'b0),.state,.write,.addr,.be,.wdata,.rdata,
        .link_up(1'b1),.dl_up(1'b1),.dl_active(1'b1),.link_width(5'd1),.gen(3'd5),
        .eq_event(3'b0),.bw_event(2'b0),.pme(1'b0),
        .retrain,.force_eq,.legacy_irq,.root_msi_write);

    task automatic wr(input logic [11:0] a, input logic [31:0] v, input logic [3:0] e);
        addr=a; wdata=v; be=e; write=1;
        @(negedge clk); write=0;
    endtask
    task automatic check_link(input logic [5:0] phase, input bit training, managed, irq, msi);
        state=phase; #1;
        if ({rdata[27],rdata[30],legacy_irq,root_msi_write}!=={training,managed,irq,msi})
            $fatal(1,"state %0d Link %h INTx %b MSI %b",phase,rdata,legacy_irq,root_msi_write);
        @(negedge clk);
    endtask

    initial begin
        repeat (2) @(negedge clk); rst_n=1;
        for (int mode=0; mode<2; mode++) begin
            wr(12'h050,mode<<16,4);
            wr(12'h124,1,1);
            state=L1_IDLE;
            wr(12'h070,32'h420,3);
            check_link(L1_IDLE,1,0,0,0);
            check_link(RC_LOCK,1,0,0,0);
            check_link(RC_CONFIG,1,0,0,0);
            check_link(RC_IDLE,1,0,0,0);
            if (!retrain || !force_eq) $fatal(1,"lost directed equalization at wake");
            check_link(L0,1,0,0,0);
            check_link(RC_EXIT,1,0,0,0);
            check_link(RC_LOCK,1,0,0,0);
            check_link(EQ1,1,0,0,0);
            check_link(EQ2,1,0,0,0);
            check_link(EQ3,1,0,0,0);
            check_link(RC_LOCK,1,0,0,0);
            check_link(RC_CONFIG,1,0,0,0);
            check_link(RC_IDLE,1,0,0,0);
            check_link(L0,0,1,!mode,mode);
            check_link(L0,0,1,!mode,0);
            wr(12'h070,32'h40000000,8);
            check_link(L0,0,0,0,0);
        end
        $display("PASS L1 wake followed by directed equalization, LBMS, INTx, MSI and W1C");
        $finish;
    end
endmodule
