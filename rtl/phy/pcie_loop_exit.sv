// A Loopback Slave keeps the PHY bypass active through the first four
// symbols of the fourth consecutive EIOS. Check the first three in full.
module pcie_loop_exit #(
    parameter int PIPE_WIDTH=32
) (
    input  logic clk, rst_n, enable, step, start_block,
    input  logic [2:0] gen,
    input  logic [1:0] header,
    input  logic [PIPE_WIDTH-1:0] data,
    input  logic [PIPE_WIDTH/8-1:0] data_k,
    output logic done
);
    import pcie_pkg::*;
    localparam int B=PIPE_WIDTH/8;
    logic [1:0] run, run_d, idl, idl_d;
    logic [2:0] comma, comma_d;
    logic [11:0] groups, groups_d;
    logic [4:0] pos, pos_d;
    always @* begin : scan
        logic [7:0] sym;
        logic is_idl, eios;
        run_d=run; pos_d=pos; done=0;
        comma_d=comma; idl_d=idl; groups_d=groups;
        for (int i=0;i<B;i++) begin
            sym=data[8*i+:8];
            is_idl=data_k[i] && sym==IDL;
            eios=comma_d[2] && ((&idl_d) || (is_idl && |idl_d));
            if (enable && step) begin
                if (gen<3) begin
                    // Check all alignments, including a COM inside a bad
                    // candidate. Each valid group has at least two IDLs.
                    if (eios && (gen==1 || (groups_d[3] && groups_d[7] && groups_d[11]))) done=1;
                    groups_d={groups_d[10:0],eios};
                    comma_d={comma_d[1:0],data_k[i] && sym==COM};
                    idl_d={idl_d[0],is_idl};
                end else begin
                    if (i==0 && start_block) begin
                        if (pos_d!=0 || header!=HDR_OS) run_d=0;
                        pos_d=header==HDR_OS ? 1 : 0;
                    end else if (pos_d!=0) pos_d=pos_d+1'b1;
                    else run_d=0;
                    if (sym!=EIOS) begin pos_d=0; run_d=0; end
                    if (pos_d==4 && run_d==3) done=1;
                    if (pos_d==16) begin pos_d=0; run_d=run_d+1'b1; end
                end
            end
        end
    end
    always_ff @(posedge clk) begin
        if (!rst_n || !enable) begin
            run<=0; pos<=0; comma<=0; idl<=0; groups<=0;
        end else if (step) begin
            run<=run_d; pos<=pos_d; comma<=comma_d; idl<=idl_d; groups<=groups_d;
        end
    end
endmodule
