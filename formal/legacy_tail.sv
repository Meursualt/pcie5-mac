// One legacy ordered set surrounded by data. Each step accepts one
// PIPE word. Bubbles can occur anywhere and may carry unrelated pins.
module proof_legacy_tail (
    input logic clk, step, gen2, exit_set, ts2, flip,
    input logic [2:0] bit_index,
    input logic [7:0] exit_data,
    input logic [1:0] offset,
    input logic [31:0] pins, decoded,
    input logic [3:0] bubble_k
);
    import pcie_pkg::*;
    logic rst_n=0, idle=1;
    logic fast, choose_exit, second, corrupt;
    logic [2:0] index;
    logic [7:0] last_data;
    logic [1:0] lead;
    always_ff @(posedge clk) begin
        rst_n<=1; idle<=!rst_n;
        if (!rst_n) begin
            fast<=gen2; choose_exit<=exit_set; second<=ts2; corrupt<=flip;
            index<=bit_index; lead<=offset; last_data<=exit_data;
        end
    end
    // Change only symbol 15 of a TS. Its identifier must agree with
    // symbols 7..14. Base 5.0 Table 4-12 note 1 allows a
    // receiver to tolerate scrambling of the final EIEOS D symbol.
    wire eieos=fast && choose_exit, bad=corrupt && !eieos;
    wire [7:0] id=second ? TS2_ID : TS1_ID;
    wire [7:0] last_id=id ^ (8'(bad)<<index);
    wire [127:0] symbols=eieos ? {last_data,{14{EIE}},COM} :
                       {last_id,{9{id}},8'd0,8'd6,8'd32,8'd0,8'd1,COM};
    wire [15:0] keys=eieos ? 16'h7fff : 16'h0001;
    wire [3:0] expected=bad ? OS_BAD : eieos ? OS_EIEOS : second ? OS_TS2 : OS_TS1;

    for (genvar B=1;B<=4;B*=2) begin : width
        wire [4:0] first=lead & 5'(B-1), stop=first+16;
        logic [4:0] pos;
        logic emit;
        wire finish=pos<stop && pos+B>=stop;
        always_ff @(posedge clk) begin
            if (idle) pos<=0;
            else if (step && pos<20) pos<=pos+B;
            emit<=!idle && step && finish;
        end

        // Only the 16 ordered-set symbols bypass scrambling.
        wire [8*B-1:0] raw, data_in;
        wire [B-1:0] data_k, keep, want;
        for (genvar j=0;j<B;j++) begin : slot
            wire [4:0] at_byte=pos+j;
            wire [3:0] n=4'(at_byte-first);
            wire member=at_byte>=first && at_byte<stop;
            assign raw[8*j+:8]=step && member ? symbols[8*n+:8] : pins[8*j+:8];
            assign data_in[8*j+:8]=step && member ? symbols[8*n+:8] : decoded[8*j+:8];
            assign data_k[j]=step ? member && keys[n] : bubble_k[j];
            assign want[j]=step && !member && !(finish && bad);
        end
        wire valid;
        wire [3:0] kind, tail;
        pcie_os_rx #(.PIPE_WIDTH(8*B)) dut(
            .clk,.rst_n,.idle,.step,.gen(fast ? 3'd2 : 3'd1),.symbol_error(1'b0),
            .shortened('0),.extended(1'b0),.start_block(1'b0),.header(HDR_OS),
            .raw,.data_in,.data_k,.keep,.os_valid(valid),.os_kind(kind),.os_tail(tail));

        wire [4:0] left=stop-pos;
        wire collecting=pos>first && pos<stop;
        always_comb if (!idle) begin
            assert(keep==want);
            assert(valid==emit && tail==OS_DATA);
            if (valid) assert(kind==expected);

            // Induction tracks just the accepted ordered-set prefix.
            assert(rst_n && pos<=20 && pos%B==0);
            assert(dut.mode==(collecting ? dut.COLLECT : dut.STREAM));
            assert(!dut.damaged && !dut.idl_needed);
            if (collecting) begin
                assert(dut.count==pos-first);
                assert((dut.history & ({128{1'b1}}<<(8*left)))==(symbols<<(8*left)));
                assert((dut.history_k & (16'hffff<<left))==(keys<<left));
            end
            cover(valid && kind==OS_TS1 && first==0);
            cover(valid && kind==OS_TS2 && first==B-1);
            cover(valid && kind==OS_EIEOS && first==B-1 && last_data!=TS1_ID);
            cover(valid && kind==OS_BAD && first==B-1);
            cover(!step && finish);
            if (B>1) cover(step && finish && bad && first==1 && raw!=data_in);
        end
    end
endmodule
