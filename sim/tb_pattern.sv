module tb_pattern;
    import pcie_pkg::*;
    bit clk, rst_n, enable, step=1, modified, jitter, sos;
    bit [2:0] gen=1, lane;
    bit [3:0] preset=4;
    bit [7:0] error_status=8'h81;
    bit [31:0] raw, decoded;
    bit [3:0] keep, rx_k;
    bit aligned, receive_error, check_enable;
    wire [31:0] data;
    wire [3:0] data_k;
    wire [1:0] header;
    wire negative, boundary;
    wire [7:0] status;
    always #5 clk=!clk;
    pcie_pattern tx(.*);
    pcie_pattern_check rx(.clk,.rst_n,.step,.enable(check_enable),.legacy(gen<3),
        .aligned,.receive_error,.raw,.decoded,.data_k(rx_k),.keep,.status);
    task automatic start(input int speed, input bit modif);
        enable=0; @(negedge clk);
        gen=speed; modified=modif; enable=1;
    endtask
    task automatic word(input logic [31:0] d, input logic [3:0] k, input bit rd);
        #1;
        if (data!==d || data_k!==k || negative!==rd || header)
            $fatal(1,"legacy pattern got %h/%h/%b expected %h/%h/%b",data,data_k,negative,d,k,rd);
        @(negedge clk);
    endtask
    task automatic block128(input logic [1:0] sync, input logic [127:0] image);
        for (int i=0;i<4;i++) begin
            #1;
            if (data!==image[32*i+:32] || data_k || negative ||
                header!==(i==0 ? sync : 0) || boundary!==(i==3))
                $fatal(1,"block %0d index %0d data=%h sync=%b",tx.block_no,i,data,header);
            @(negedge clk);
        end
    endtask
    initial begin
        repeat(2) @(negedge clk); rst_n=1;
        start(1,0);
        word(32'hb5bcbcbc,7,1); word(32'hbcbc4abc,13,0);
        word(32'h4abcb5bc,5,1); word(32'h4abcb5bc,5,0);
        sos=1;
        start(2,1);
        word(32'hbcbcbcbc,15,1); word(32'h4abcb5bc,5,0);
        word(32'hbcbc8181,12,0); word(32'hfcfcfcfc,15,0);
        repeat(316) @(negedge clk);
        word(32'h1c1c1cbc,15,0); word(32'h1c1c1cbc,15,0);
        check_enable=1; raw=32'hb5bc0000; rx_k=4;
        @(negedge clk);
        raw=32'h00004abc; rx_k=1; @(negedge clk);
        if (status!==128) $fatal(1,"legacy lock across words");
        receive_error=1; repeat(132) @(negedge clk);
        if (status!==255) $fatal(1,"legacy saturation");
        receive_error=0; check_enable=0;
        start(5,0);
        block128(1,128'h0000000000000000_ffffffffffffffff);
        block128(1,128'h0000000000000000_4b55555555555555);
        block128(1,128'hffffffff00000000_4b000000f0ffffff);
        repeat(2) block128(1,128'hffffffff00000000_ffffffff00000000);
        repeat(32) block128(2,0);
        block128(1,128'h0000000000000000_ffffffffffffffff);
        lane=6; preset=9;
        block128(1,128'hffffff0700000069_96000000f0ffffff);
        block128(1,128'hffffff0f00000069_9655555555555555);
        jitter=1; block128(1,{16{8'h55}}); jitter=0;
        start(4,1);
        check_enable=1; aligned=1; keep=15; decoded=32'h01000200;
        block128(1,{4{32'hffff0000}});
        if (status!==136) $fatal(1,"count bad symbols");
        decoded=32'hffff0000; keep=3;
        repeat(256) block128(2,0);
        if (status!==136) $fatal(1,"masked symbols");
        block128(1,128'h7e81aae1_aaaaaaaa_aaaaaaaa_aaaaaaaa);
        check_enable=0;
        start(5,1);
        repeat(2) block128(1,{2{64'hffffffff00000000}});
        for (int group=0;group<256;group++) begin
            if (group!=0) block128(1,128'h7e81aae1_99999999_99999999_99999999);
            repeat(256) block128(2,0);
        end
        repeat(2) block128(1,{2{64'hffffffff00000000}});
        $display("PASS patterns: legacy delay, SOS, lock, error saturation, lane/preset, jitter, 65793 blocks");
        $finish;
    end
endmodule
