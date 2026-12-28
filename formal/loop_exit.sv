// Base 5.0 section 4.2.6.10.2. Test every possible alignment in the
// last sixteen 8b/10b symbols, independently of the RTL's group history.
module proof_loop_exit (
    input logic clk, rst_n, enable, step, gen2,
    input logic [31:0] data,
    input logic [3:0] data_k
);
    import pcie_pkg::*;
    logic started=0;
    always_ff @(posedge clk) started<=1;
    always_comb if (!started) assume(!rst_n);

    for (genvar w=0;w<3;w++) begin : width
        localparam int B=1<<w;
        wire done;
        pcie_loop_exit #(.PIPE_WIDTH(8*B)) dut(
            .clk,.rst_n,.enable,.step,.gen(gen2 ? 3'd2 : 3'd1),
            .header(2'b0),.start_block(1'b0),.data(data[8*B-1:0]),.data_k(data_k[B-1:0]),.done);

        logic [14:0] past_com, past_idl;
        wire [14+B:0] com, idl;
        assign com[14:0]=past_com;
        assign idl[14:0]=past_idl;
        wire [B-1:0] last;
        wire [11+B:0] group;
        for (genvar j=0;j<B;j++) begin
            assign com[15+j]=data_k[j] && data[8*j+:8]==COM;
            assign idl[15+j]=data_k[j] && data[8*j+:8]==IDL;
            assign last[j]=group[12+j] && (!gen2 || (group[j] && group[4+j] && group[8+j]));
        end
        for (genvar j=0;j<12+B;j++)
            assign group[j]=com[j] && $countones(idl[j+1+:3])>=2;
        always_ff @(posedge clk) begin
            if (!rst_n || !enable) begin past_com<=0; past_idl<=0; end
            else if (step) begin
                past_com<=com[B+:15];
                past_idl<=idl[B+:15];
            end
        end
        always_comb if (started && rst_n) begin
            assert(done==(enable && step && |last));
            for (int j=0;j<12;j++) assert(dut.groups[j]==group[11-j]);
            for (int j=0;j<3;j++) assert(dut.comma[j]==past_com[14-j]);
            for (int j=0;j<2;j++) assert(dut.idl[j]==past_idl[14-j]);
            cover(gen2 && done && last[0] && com[11] && com[12]);
            cover(!gen2 && done && last[B-1]);
        end
    end
endmodule
