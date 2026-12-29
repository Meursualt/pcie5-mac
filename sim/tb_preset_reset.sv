// Walk the Gen3/4/5 lane tables after the EP reconnects at Gen1.
module tb_preset_reset;
    import pcie_pkg::*;
    bit clk, rst_n, write;
    bit [5:0] state=DET_QUIET;
    bit [2:0] gen=1, preset_gen;
    bit [79:0] ts;
    bit [11:0] addr;
    wire [31:0] data[2];
    always #5 clk=!clk;
    for (genvar p=0;p<2;p++) begin : port
        wire [14:0] trained_presets;
        pcie_equalizer #(.ROOT_PORT(p==1),.GEN3_RX_HINT(3'd2)) lane(
            .clk,.rst_n,.state,.gen,.preset_gen,.proposed_gen(preset_gen),.ts,.trained_presets,
            .active(1'b1),.taps_ready(1'b1),.ts2(1'b1),.run(4'd8),.restore_eq(1'b0),.restart_eq(1'b0));
        pcie_config #(.ROOT_PORT(p==1),.LANES(1)) cfg(
            .clk,.rst_n,.state,.gen,.trained_presets,.addr,.write,.be(4'hf),.wdata(32'd0),
            .hot_reset(p==0 && (state==HOT_RESET || state==DET_QUIET)),.rdata(data[p]));
    end

    task automatic train(input logic [2:0] speed, input logic [7:0] hint);
        state=RC_LOCK; @(negedge clk);
        state=RC_CONFIG; preset_gen=speed;
        ts=0;
        if (gen<3) ts[55:48]=hint;
        else ts[63:56]=hint;
        @(negedge clk); preset_gen=0;
        state=RC_SPEED; gen=speed; @(negedge clk);
        state=L0; @(negedge clk);
    endtask
    task automatic scan(input logic [15:0] g3, input logic [7:0] g4, g5);
        addr=12'h100;
        for (int i=0;i<3;i++) begin
            #1;
            if (data[0]!==data[1]) $fatal(1,"capability header %h",addr);
            addr=data[0][31:20]; #1;
            if (data[0][15:0]!== (i==0 ? 16'h19 : i==1 ? 16'h26 : 16'h2a))
                $fatal(1,"missing capability %0d",i);
            addr=addr+(i==0 ? 12'h00c : 12'h020);
            write=1; @(negedge clk); write=0;
            if (data[0]!== (i==0 ? g3 : i==1 ? g4 : g5) ||
                data[1]!== (i==0 ? 16'h2404 : 16'h44))
                $fatal(1,"Gen%0d table %h EP %h RP %h",gen,addr,data[0],data[1]);
            addr=addr-(i==0 ? 12'h00c : 12'h020);
        end
    endtask
    initial begin
        repeat(2) @(negedge clk); rst_n=1;
        train(3,8'hb5); train(4,8'hc0); train(5,8'hb8);
        train(1,0);
        scan(16'h5600,8'h80,8'h70);
        state=HOT_RESET; @(negedge clk);
        state=DET_QUIET; @(negedge clk);
        state=L0; @(negedge clk);
        scan(16'h7f00,8'hf0,8'hf0);
        train(5,8'ha8);
        scan(16'h7f00,8'hf0,8'h50);
        $display("PASS Gen1 reconnect, EP preset defaults, RP hardware values and Gen5 bypass");
        $finish;
    end
endmodule
