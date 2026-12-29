// Substitute any one IDL including its K bit. Follow the first EIOS
// with arbitrary symbols at Gen1, or a second such set at Gen2.
module proof_idle_entry (
    input logic clk, step, gen2, add_skip, symbol_error,
    input logic [1:0] offset, first, second,
    input logic [8:0] a, b,
    input logic [35:0] garbage
);
    import pcie_pkg::*;
    function automatic logic [35:0] entry(input logic [1:0] which, input logic [8:0] loss);
        entry={{3{1'b1,IDL}},1'b1,COM};
        if (which<3) entry[9+9*which+:9]=loss;
    endfunction
    logic rst_n=0, idle=1, skip, high;
    logic [1:0] lead;
    logic [35:0] left, right;
    always_ff @(posedge clk) begin
        rst_n<=1; idle<=!rst_n;
        if (!rst_n) begin
            lead<=offset; skip<=add_skip; high<=gen2;
            left<=entry(first,a); right<=gen2 ? entry(second,b) : garbage;
        end
    end

    for (genvar w=0;w<3;w++) begin : width
        localparam int B=1<<w;
        wire [1:0] start=lead & 2'(B-1);
        wire [4:0] first_end=start+(left[26:9]=={2{1'b1,IDL}} ? 5'd3 : 5'd4);
        wire [4:0] length=(skip ? 10 : 8)+start;
        wire [143:0] symbols=(skip ? {right,1'b1,SKP,1'b1,COM,left} :
                              {18'b0,right,left})<<(9*start);
        logic [4:0] pos;
        logic [2:0] count;
        wire [B*8-1:0] word;
        wire [B-1:0] keys, keep, past_eios;
        // A second COM can open a later EIOS. Its last symbol can
        // still carry a PIPE error when the older candidate completes.
        wire [4:0] boundary=start+5'd4+5'(left[17:9]=={1'b1,COM});
        wire valid, drained;
        wire [3:0] kind, tail;
        wire advance=!idle && pos<length && step;
        for (genvar i=0;i<B;i++) begin
            assign {keys[i],word[8*i+:8]}=symbols[(pos+i)*9+:9];
            always_comb if (rst_n && !idle) begin
                assert(keep[i]==(advance && (pos+i<start || (high && pos+i>=length))));
                if (advance) assert(past_eios[i]==(!high && pos+i>=boundary));
            end
        end
        pcie_os_rx #(.PIPE_WIDTH(B*8)) dut(
            .shortened('0),.extended(1'b0),.clk,.rst_n,.idle,.step(advance),.symbol_error,.gen(high ? 3'd2 : 3'd1),
            .start_block(1'b0),.header(2'd0),.raw(word),.data_in(word),.data_k(keys),
            .keep,.drained,.past_eios,.os_valid(valid),.os_kind(kind),.os_tail(tail));
        wire [2:0] total=count+3'(valid && kind==OS_EIOS)+3'(valid && tail==OS_EIOS);
        always_ff @(posedge clk) begin
            if (idle) begin count<=0; pos<=0; end
            else begin
                count<=total;
                if (advance) pos<=pos+B;
            end
        end
        always_comb if (!idle) begin
            assert(!valid || (kind==OS_EIOS || kind==OS_SKP));
            assert(!valid || (tail==OS_DATA || tail==OS_EIOS || tail==OS_SKP));
            assert(drained==(!high && total!=0));
            if (!high && count!=0) assert(!valid);
            if (pos<first_end) assert(total==0);
            else if (!high || pos<start+(skip ? 9 : 7)) assert(total==1);
            if (high && pos>=length) assert(total==2);
            cover(!high && advance && pos==boundary-1 &&
                  left[17:9]=={1'b1,COM} && past_eios[0]==0);
            cover(!high && pos>=length && total==1 && skip && start==B-1 &&
                  right=={{3{1'b1,IDL}},1'b1,COM});
            cover(high && pos>=length && total==2 && skip && start==B-1 &&
                  left[17:9]=={1'b1,COM} && right[26:18]=={1'b1,COM});
        end
    end
endmodule
