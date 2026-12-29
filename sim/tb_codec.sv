module codec_scenario #(parameter int W = 32) (input logic clk, output logic done);
    import pcie_pkg::*;
    logic rst_n, idle, step, disable_scramble, precode, start_block;
    logic [2:0] gen, seed_index;
    logic [1:0] header;
    logic [W/8-1:0] data_k;
    logic [W-1:0] din;
    wire [W-1:0] encoded, decoded;
    wire [22:0] tx_lfsr, rx_lfsr;
    wire tx_par, rx_par, rx_err;
    logic [127:0] actual, result, packet;
    logic fault;
    bit clear_parity;
    wire [3:0] skp_check;
    pcie_os_rx #(.PIPE_WIDTH(W)) parser(
        .shortened('0),.extended(1'b0),.clk,.rst_n,.idle,.step,.gen,.start_block,.header,.data_k,.symbol_error(1'b0),
        .data_in(decoded),.raw(encoded),.skp_check);
    pcie_lane_codec #(.PIPE_WIDTH(W)) tx (.shortened('0),.*, .data_in(din), .data_out(encoded),
        .controls(header==HDR_DATA ? '0 : {data_k,din}),
        .lfsr(tx_lfsr), .parity(tx_par), .parity_error(),.retimer_error());
    pcie_lane_codec #(.PIPE_WIDTH(W),.RX(1)) rx (.shortened('0),.*, .data_in(encoded), .data_out(decoded),
        .controls({data_k,encoded}),
        .lfsr(rx_lfsr), .parity(rx_par), .parity_error(rx_err),.retimer_error());

    task automatic send(input logic [127:0] block, input logic [15:0] kval,
                        input logic [1:0] hdr, input int bytes);
        fault=0;
        for (int i=0; i<bytes*8; i+=W) begin
            din=block[i+:W]; data_k=kval[i/8+:W/8]; start_block=i==0;
            header=i==0 ? hdr : 0;
            step=0;
            @(negedge clk);
            step=1;
            #1;
            actual[i+:W]=encoded;
            result[i+:W]=decoded;
            fault |= rx_err;
            @(negedge clk);
        end
        if (tx_lfsr!==rx_lfsr || tx_par!==rx_par) $fatal(1,"%m lost synchronism");
        step=0;
    endtask

    task automatic parity_resume;
        // Seed 0 has an even mask in its first data block. Toggle bit 0
        // so both directions carry odd parity into Electrical Idle.
        for (int speed_change=0;speed_change<2;speed_change++) begin
            send(exit_pattern(gen),0,HDR_OS,16);
            send(1,0,HDR_DATA,16);
            if (!tx_par) $fatal(1,"%m missing odd parity");
            send({16{EIOS}},0,HDR_OS,16);
            idle=1; clear_parity=speed_change;
            repeat(3) @(negedge clk);
            idle=0; clear_parity=0;
            send(exit_pattern(gen),0,HDR_OS,16);
            if (tx_par!==!speed_change || rx_par!==tx_par) $fatal(1,"%m idle parity");
            send({8'h9c,8'h38,speed_change ? 8'h19 : 8'hf9,SKP_CTL,{12{skp_id(gen)}}},0,HDR_OS,16);
            if (fault || tx_par) $fatal(1,"%m Control SKP after idle");
        end
    endtask

    // Drive both polarities of accumulated disparity. Re-seeding between
    // training sets leaves the DC balance intact while repeating the mask.
    task automatic balance_check;
        int dc, limit, flags;
        logic [127:0] mask, training;
        mask=128'h07c34f04c1756a50ced8c6539894bd6c;
        gen=3; seed_index=0; idle=1;
        @(negedge clk);
        idle=0; dc=0; flags=0;
        for (int i=0; i<48; i++) begin
            send({8{16'hff00}},0,HDR_OS,16);
            training={{6{TS1_ID}},72'b0,TS1};
            if (i<36) training[79:8] = mask[79:8] ^ {72{i<12}};
            send(training,0,HDR_OS,16);
            for (int b=0; b<16; b++) begin
                dc += 2*$countones(actual[8*b+:8])-8;
                if (dc>511) begin dc=511; flags|=1; end
                if (dc< -511) begin dc=-511; flags|=2; end
                if (b==11) limit=dc;
            end
            if (actual[119:112] !== (limit>31 ? 8'h20 : limit< -31 ? 8'hdf :
                                     TS1_ID ^ mask[119:112])) $fatal(1,"%m symbol 14");
            if (actual[127:120] !== (limit>15 ? 8'h08 : limit< -15 ? 8'hf7 :
                                     TS1_ID ^ mask[127:120])) $fatal(1,"%m symbol 15");
        end
        if (flags!=3) $fatal(1,"%m saturation coverage");
    endtask

    initial begin
        logic [22:0] saved;
        logic [255:0] samples;
        done=0; rst_n=0; idle=1; step=0; gen=1; seed_index=0; precode=0;
        disable_scramble=0; start_block=0; header=0; din=0; data_k=0;
        repeat (2) @(negedge clk);
        rst_n=1;
        for (int g=1; g<=5; g++) begin
            gen=g; idle=1; clear_parity=1;
            @(negedge clk);
            idle=0; clear_parity=0;
            // Appendix C.1 and C.2, first 16 bytes after initialization.
            send(0,0,HDR_DATA,16);
            if (result!==0 || actual!==(g<3 ? 128'h8dbf6dbea6286e728202e7b214c017ff :
                                               128'h07c34f04c1756a50ced8c6539894bd6c))
                $fatal(1,"%m Gen%0d sequence %h",g,actual);
            if (g<3) begin
                send({{10{TS1_ID}},8'h00,8'h3e,8'h20,PAD,PAD,COM},7,0,16);
                if (actual!==result || actual[31:0]!==32'h20f7f7bc)
                    $fatal(1,"%m legacy TS");
                send({SKP,SKP,SKP,COM},15,0,4);
                if (tx_lfsr!==23'hffff) $fatal(1,"%m COM/SKP");
                send(32'hfd0040fb,9,0,4);
                if (actual[31:0]!==32'hfdc057fb || result[31:0]!==32'hfd0040fb)
                    $fatal(1,"%m mixed control");
                disable_scramble=1;
                send(32'hdeadbeef,0,0,4);
                if (actual[31:0]!==32'hdeadbeef) $fatal(1,"%m disable");
                disable_scramble=0;
            end else begin
                precode=1;
                send({8{16'hff00}},0,HDR_OS,16);
                if (tx_lfsr!==23'h1dbfbc) $fatal(1,"%m EIEOS");
                send(0,0,HDR_DATA,16);
                if (actual!==(g==5 ? 128'hfd413afc40d3263045b7bdce887394db :
                                      128'h07c34f04c1756a50ced8c6539894bd6c) || result!==0)
                    $fatal(1,"%m Gen%0d precoder",g);
                saved=tx_lfsr;
                packet={{16{skp_id(gen)}}};
                packet[103:96]=g==3 ? SKP_END : SKP_CTL;
                packet[111]=tx_par;
                send(packet,0,HDR_OS,16);
                if (fault || tx_lfsr!==saved || actual!==packet || tx_par)
                    $fatal(1,"%m SKP parity");
                if (gen==3) begin
                    packet[111]=1;
                    send(packet,0,HDR_OS,16);
                    if (fault) $fatal(1,"%m parity checked outside data stream");
                end
                send(0,0,HDR_DATA,16);
                packet[111]=!tx_par;
                send(packet,0,HDR_OS,16);
                if (!fault) $fatal(1,"%m missed parity error");
                for (int i=0; i<16; i++) begin
                    packet={{10{TS1_ID}},8'h00,8'h3e,8'h20,8'h00,8'h00,TS1};
                    send(packet,0,HDR_OS,16);
                    if (result[111:0]!==packet[111:0] || actual[7:0]!==TS1)
                        $fatal(1,"%m TS training descrambler");
                end
                if (g>=4) parity_resume();
                precode=0;
            end
        end
        samples=256'h09d8ea9c_f527a1a0_fcff4b3c_fc0f6d40_00f0267c_91bc718c_914c57f0_9894bd6c;
        for (int i=0; i<8; i++) begin
            seed_index=i;
            send({2{64'hffffffff00000000}},0,HDR_OS,16);
            send(0,0,HDR_DATA,16);
            if (actual[31:0]!==samples[32*i+:32]) $fatal(1,"%m seed %0d",i);
        end
        balance_check();
        done=1;
    end
endmodule

module tb_codec;
    bit clk;
    always #5 clk=!clk;
    wire [2:0] done;
    for (genvar i=0; i<3; i++) codec_scenario #(8<<i) test(clk,done[i]);
    initial begin
        wait (&done);
        $display("PASS lane coding: scramblers, controls, training, SKP parity and Gen5 precoding");
        $finish;
    end
    initial #100000 $fatal(1,"lane codec timeout");
endmodule
