// Four-state companion to the ordered-set proofs. Keep good EIEOS
// suffixes even with an unknown bit in the final D character.
module legacy_tail_lane #(parameter int W=32) (output bit done);
    import pcie_pkg::*;
    localparam int B=W/8;
    bit clk, rst_n, idle, step;
    bit [2:0] gen;
    logic [W-1:0] raw, data_in;
    logic [B-1:0] data_k;
    wire [B-1:0] keep;
    wire os_valid;
    wire [3:0] os_kind, os_tail;
    pcie_os_rx #(.PIPE_WIDTH(W)) dut(
        .clk,.rst_n,.idle,.step,.gen,.symbol_error(1'b0),.extended(1'b0),
        .shortened(B'(0)),.start_block(1'b0),.header(HDR_OS),
        .raw,.data_in,.data_k,.keep,.os_valid,.os_kind,.os_tail);

    task automatic beat(input bit [B-1:0] mask, input bit [3:0] want=OS_DATA);
        #1;
        if (keep!==mask) $fatal(1,"Gen%0d W%0d raw=%h keep=%b expected %b",gen,W,raw,keep,mask);
        clk=1; #1;
        if (os_valid!==(want!=OS_DATA) || os_tail!==OS_DATA || (os_valid && os_kind!==want))
            $fatal(1,"Gen%0d W%0d valid=%b kind=%d tail=%d expected %d",gen,W,os_valid,os_kind,os_tail,want);
        clk=0; #1;
    endtask

    task automatic send(input int lead, input bit [3:0] kind, input int unknown_bit=-1);
        logic [7:0] id;
        logic [127:0] symbols;
        logic [23:0] keys;
        logic [191:0] pins, decoded;
        bit [B-1:0] prefix;
        id=kind==OS_TS1 ? TS1_ID : TS2_ID;
        symbols=kind==OS_EIEOS ? {TS1_ID,{14{EIE}},COM} :
                {{10{id}},8'd0,8'd6,8'd32,8'd0,8'd1,COM};
        if (unknown_bit>=0) symbols[120+unknown_bit]=1'bx;
        keys=(kind==OS_EIEOS ? 24'h7fff : 24'd1)<<lead;
        // Ordinary data can look like COM before descrambling.
        pins={24{COM}}; decoded={24{8'h52}};
        pins[8*lead+:128]=symbols; decoded[8*lead+:128]=symbols;
        prefix=B'((1<<lead)-1);
        for (int pos=0;pos<=16+B;pos+=B) begin
            if (pos==16) begin
                step=0; raw='x; data_in='x; data_k='x;
                beat(0);
            end
            step=1; raw=pins[8*pos+:W]; data_in=decoded[8*pos+:W]; data_k=keys[pos+:B];
            if (pos==16) begin
                if (unknown_bit>=0 && kind!=OS_EIEOS) beat(0,OS_BAD);
                else beat(~prefix,kind);
            end else beat(pos==0 ? prefix : pos<16 ? '0 : '1);
        end
    endtask

    initial begin
        idle=1; gen=1; beat(0); rst_n=1;
        for (int g=1;g<=2;g++) begin
            gen=g; idle=1; step=0; beat(0); idle=0;
            for (int lead=1;lead<B;lead++) begin
                for (int n=-1;n<8;n++) begin
                    send(lead,OS_TS1,n);
                    send(lead,OS_TS2,n);
                    if (g==2) send(lead,OS_EIEOS,n);
                end
            end
        end
        $display("PASS Gen1/2 W%0d legacy suffix, unknown TS ID and Gen2 EIEOS",W);
        done=1;
    end
endmodule

module tb_legacy_tail;
    wire half_done, full_done;
    legacy_tail_lane #(.W(16)) halfword(half_done);
    legacy_tail_lane #(.W(32)) word32(full_done);
    initial begin wait(half_done && full_done); $finish; end
endmodule
