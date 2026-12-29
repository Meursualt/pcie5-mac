// Two back-to-back ordered sets. A PIPE beat can overlap both of
// them. Compare delivered sets to the byte intervals exposed to faults.
module proof_ts_fault (
    input logic clk, symbol_error,
    input logic [1:0] offset,
    input logic [2:0] speed,
    input logic [5:0] gap
);
    import pcie_pkg::*;
    logic rst_n=0, idle=1;
    logic [2:0] gen;
    logic [1:0] lead;
    logic [5:0] gap_at, cycle;
    always_comb if (!rst_n) assume(speed>=1 && speed<=5);
    always_ff @(posedge clk) begin
        rst_n<=1;
        idle<=!rst_n;
        if (!rst_n) begin
            gen<=speed; lead<=offset; gap_at<=gap;
        end
        cycle<=idle ? 0 : cycle+1'b1;
    end

    wire legacy=gen<=2;
    wire [127:0] ts1=legacy ? {{10{TS1_ID}},40'b0,COM} : {{6{TS1_ID}},72'b0,TS1};
    wire [127:0] ts2=legacy ? {{10{TS2_ID}},40'b0,COM} : {{9{TS2_ID}},48'b0,TS2};
    for (genvar w=0;w<3;w++) begin : width
        localparam int B=1<<w;
        wire [1:0] start=legacy ? lead & 2'(B-1) : 0;
        wire [287:0] stream={32'b0,ts2,ts1}<<(8*start);
        wire [35:0] codes=legacy ? 36'h10001<<start : 0;
        logic [5:0] pos;
        wire [5:0] stop=pos+B;
        wire [5:0] middle=start+16, last=start+32;
        wire advance=!idle && pos<last && cycle!=gap_at;
        wire [8*B-1:0] bytes_in=stream[8*pos+:8*B];
        wire valid;
        wire [3:0] kind;
        pcie_os_rx #(.PIPE_WIDTH(B*8)) dut(
            .shortened('0),.extended(1'b0),.clk,.rst_n,.idle,.step(advance),.gen,.symbol_error,
            .start_block(!legacy && pos[3:0]==0),.header(HDR_OS),
            .raw(bytes_in),.data_in(bytes_in),.data_k(codes[pos+:B]),
            .os_valid(valid),.os_kind(kind));

        // Reference positions are half-open intervals in the stream.
        logic first_bad, second_bad, emit1, emit2;
        wire corrupt1=first_bad || (symbol_error && stop>start && pos<middle);
        wire corrupt2=second_bad || (symbol_error && stop>middle && pos<last);
        always_ff @(posedge clk) begin
            emit1<=advance && pos<middle && stop>=middle && !corrupt1;
            emit2<=advance && stop>=last && !corrupt2;
            if (idle) begin
                pos<=0; first_bad<=0; second_bad<=0;
            end else if (advance) begin
                pos<=stop; first_bad<=corrupt1; second_bad<=corrupt2;
            end
        end
        always_comb if (!idle) begin
            assert(valid==(emit1 || emit2));
            if (valid) assert(kind==(emit1 ? OS_TS1 : OS_TS2));
            if (cycle>=33) assert(pos>=last);
            cover(emit2 && first_bad && start==B-1);
            cover(emit2 && gen==5 && !first_bad);
            if (B>1) cover(advance && symbol_error && pos<middle && stop>middle);
        end
    end
endmodule
