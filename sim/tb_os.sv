module os_scenario #(parameter int W=32) (input logic clk, output logic done);
    import pcie_pkg::*;
    logic rst_n, idle, step, start_block;
    logic [1:0] header;
    logic [2:0] gen;
    logic [3:0] kind;
    logic [7:0] link_id, lane_id, n_fts, rates, control;
    logic pl, pn, parity, after_data;
    logic [30:0] eq;
    logic [22:0] lfsr;
    logic [14:0] command;
    wire [127:0] symbols;
    wire [15:0] ks;
    pcie_os_tx tx(.*, .pad_link(pl), .pad_lane(pn), .margin(command), .data_k(ks));
    logic [W-1:0] data_in;
    logic [W/8-1:0] data_k;
    wire [W/8-1:0] keep;
    wire os_valid, pad_link, pad_lane, inverted, margin_valid;
    wire [3:0] os_kind, os_tail;
    wire [79:0] ts;
    wire [14:0] margin;
    pcie_os_rx #(.PIPE_WIDTH(W)) rx(.shortened('0),.extended(1'b0),.*,.collecting(),.drained(),.past_eios(),.truncated(),.skp_check(),.raw(data_in),.symbol_error(1'b0));

    task automatic feed(input logic [191:0] bytes, input logic [23:0] keys,
                        input int size, input logic [3:0] expected);
        int events;
        events=0;
        for (int i=0; i<size; i+=W/8) begin
            data_in=bytes[i*8+:W]; data_k=keys[i+:W/8];
            start_block=(i==0) && gen>=3;
            header=start_block ? HDR_OS : 0;
            step=1;
            #1;
            if (|keep) $fatal(1,"%m ordered set leaked to data");
            @(negedge clk);
            if (os_valid) begin
                events++;
                if (expected==OS_CTL && (margin_valid !== (bytes==symbols)))
                    $fatal(1,"%m bad margin validation");
                if (os_tail!=OS_DATA || os_kind!==expected)
                    $fatal(1,"%m Gen%0d at %0d wanted %0d got %0d",gen,i,expected,os_kind);
            end
            step=0;
            @(negedge clk);
            if (os_valid) $fatal(1,"%m repeated event");
        end
        if (events!=1) $fatal(1,"%m missing or duplicate event for kind %d",expected);
        if (gen==1 && expected==OS_EIOS) begin
            idle=1; @(negedge clk); idle=0;
        end
    endtask
    task automatic transfer(input logic [3:0] request);
        kind=request;
        #1;
        feed(symbols,ks,gen<3 && (kind==OS_EIOS || kind==OS_SKP || kind==OS_FTS) ?
            4 : 16,request);
    endtask
    initial begin
        logic [191:0] extended;
        done=0; rst_n=0; idle=1; step=0; gen=1; header=0; start_block=0;
        kind=0; link_id=8'h11; lane_id=15; n_fts=32; rates=8'h3e; control=0;
        pl=0; pn=0; parity=1; after_data=1; lfsr=23'h1dbfbc; command=15'h5191;
        eq=0; data_in=0; data_k=0;
        repeat (2) @(negedge clk);
        rst_n=1;
        for (int g=1; g<=5; g++) begin
            gen=g; idle=1; eq=0;
            @(negedge clk);
            idle=0; pl=1; pn=1;
            transfer(OS_TS1);
            if (!pad_link || !pad_lane || inverted || ts[47:8]!==40'h003e20f7f7)
                $fatal(1,"%m TS1 PAD");
            pl=0; pn=0;
            eq=gen<3 ? 31'hb8 : 31'h01_11_28_39;
            transfer(OS_TS1);
            if (pad_link || pad_lane || ts[23:8]!==16'h0f11 || inverted)
                $fatal(1,"%m TS1 link/lane");
            if (gen>=3) begin
                if (^symbols[79:48]) $fatal(1,"%m EQ parity generation");
                feed(symbols ^ (128'd1<<79),ks,16,OS_BAD);
            end else begin
                feed(symbols ^ {{80{1'b1}},48'b0},ks,16,OS_TS1);
                if (!inverted) $fatal(1,"%m missed EQ polarity inversion");
                eq=0;
                #1;
                feed(symbols ^ {{80{1'b1}},48'b0},ks,16,OS_TS1);
                if (!inverted) $fatal(1,"%m missed polarity inversion");
                link_id=8'hf7;
                transfer(OS_TS1);
                if (pad_link) $fatal(1,"%m numeric link mistaken for PAD");
                link_id=17;
            end
            eq=gen<3 ? 31'hb8 : 31'hb8_90;
            transfer(OS_TS2);
            if (symbols[(gen<3 ? 48 : 56)+:8]!==8'hb8) $fatal(1,"%m preset");
            feed(symbols ^ (128'd1<<88),ks,16,OS_BAD);
            transfer(OS_EIOS);
            if (gen>=3) feed({4{EIOS}},0,4,OS_EIOS);
            else begin
                feed({IDL,8'h00,IDL,COM},11,4,OS_EIOS);
                feed({IDL,IDL,8'h00,COM},13,4,OS_EIOS);
            end
            transfer(OS_FTS);
            if (gen>=2) transfer(OS_EIEOS);
            transfer(OS_SKP);
            if (gen>=3) begin
                if (symbols[127:96]!==32'hbcbf9de1) $fatal(1,"%m SKP trailer");
                for (int n=1; n<=5; n++) begin
                    extended={24{skp_id(gen)}};
                    extended[n*32+:32]=symbols[127:96];
                    feed(extended,0,n*4+4,OS_SKP);
                end
                if (gen>=4) begin
                    transfer(OS_CTL);
                    if (margin!==command) $fatal(1,"%m margin command");
                    feed(symbols^(128'd1<<105),0,16,OS_CTL);
                end
                transfer(OS_SDS);
            end
            start_block=gen>=3; header=HDR_DATA; data_in=0; data_k=0; step=1;
            #1;
            if (!(&keep)) $fatal(1,"%m did not resume data");
            @(negedge clk);
            step=0;
        end
        done=1;
    end
endmodule
module tb_os;
    bit clk;
    always #5 clk=!clk;
    wire [2:0] done;
    for (genvar i=0; i<3; i++) os_scenario #(8<<i) test(clk,done[i]);
    initial begin
        wait (&done);
        $display("PASS ordered sets: TS1/TS2, polarity, EIOS/EIEOS, FTS, SDS, SKP lengths and margin");
        $finish;
    end
    initial #100000 $fatal(1,"ordered sets timeout");
endmodule
