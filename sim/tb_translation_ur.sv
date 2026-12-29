// Unsupported ATS translations use the normal Non-Posted UR path.
// An ordinary MRd with the same last-DW offset crosses the page.
module tb_translation_ur;
    import pcie_tlp_pkg::*;
    bit clk, rst_n, cpl_ready, bus_master=1;
    bit [1:0] rx_valid;
    bit [2367:0] rx_tlp;
    bit [21:0] rx_len;
    wire [1:0] rx_ready, unsupported;
    wire [1183:0] cpl;
    wire [10:0] cpl_len;
    wire cpl_valid, malformed, mem_np_valid, cfg_write;
    always #5 clk=!clk;
    pcie_completer #(.ROOT_PORT(1)) dut(
        .clk,.rst_n,.dl_up(rst_n),.bdf(16'h0010),.rx_np_upstream(bus_master),.memory_enable(1'b0),
        .next_mps(3'd0),.mps(3'd0),.rx_valid,.rx_ready,.rx_tlp,.rx_len,.unsupported,.malformed,
        .mem_np_valid,.cfg_write,.cpl,.cpl_len,.cpl_valid,.cpl_ready);

    task automatic send(input bit wide, translation, input int off, words, input bit [1:0] attr=2'b10);
        logic [127:0] h;
        logic [95:0] expected;
        bit cross_page;
        cross_page=!translation && off+4*words>4096;
        h=request_header(MRD,(wide ? 64'h1_00000000 : 0)+off,0,16'h0100,0,8'ha5,words,15,15);
        h[15:11]=5'b10111; // T9, TC, T8
        h[19:18]=translation;
        h[21:20]=attr; // Exercise both values of reserved Attr[0] on AT=01.
        rx_tlp[1184+:128]=h; rx_len[21:11]=3+wide; rx_valid=2;
        #1;
        if (rx_ready[1]!==1 || malformed!==cross_page || unsupported[1]!==!cross_page)
            $fatal(1,"classification wide=%b translation=%b off=%h",wide,translation,off);
        @(negedge clk); rx_valid=0;
        if (!cross_page) begin
            expected=96'h00a50001_00201000_0000b80a;
            expected[21:20]={attr[1],attr[0] && !translation};
            {expected[51:48],expected[63:56]}=4*words;
            repeat(2) begin
                if (cpl_valid!==1 || cpl_len!==3 || cpl[95:0]!==expected)
                    $fatal(1,"AT=%b Attr=%b UR=%h",translation,attr,cpl[95:0]);
                @(negedge clk);
            end
            cpl_ready=1; @(negedge clk); cpl_ready=0;
        end
        if (cpl_valid!==0 || rx_ready[1]!==1) $fatal(1,"completion count");
    endtask
    always @(posedge clk) if (rst_n && (mem_np_valid || cfg_write)) $fatal(1,"target access");
    initial begin
        repeat(2) @(negedge clk); rst_n=1;
        for (int w=0;w<2;w++) begin
            send(w,1,0,2);
            send(w,1,4092,2);
            send(w,1,4092,32);
            send(w,0,4092,2);
        end
        // Force ordinary reads down the UR path for a direct comparison.
        bus_master=0;
        for (int i=0;i<16;i++) send(i[3],i[2],0,2,i[1:0]);
        $display("PASS RP: 32/64-bit translations, page checks and 16 UR attribute cases");
        $finish;
    end
endmodule
