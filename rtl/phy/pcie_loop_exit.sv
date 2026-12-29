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
    logic [1:0] run, idl, idl_d;
    logic [2:0] comma, comma_d;
    logic [11:0] groups, groups_d;
    localparam int P=$clog2(16/B);
    logic [P-1:0] pos;
    logic [B-1:0] legacy_done;
    always @* begin : scan
        logic [7:0] sym;
        logic is_idl, eios;
        // Check every alignment, including a COM inside a bad candidate.
        comma_d=comma; idl_d=idl; groups_d=groups;
        for (int i=0;i<B;i++) begin
            sym=data[8*i+:8];
            is_idl=data_k[i] && sym==IDL;
            eios=comma_d[2] && ((&idl_d) || (is_idl && |idl_d));
            legacy_done[i]=eios && (gen==1 || (groups_d[3] && groups_d[7] && groups_d[11]));
            groups_d={groups_d[10:0],eios};
            comma_d={comma_d[1:0],data_k[i] && sym==COM};
            idl_d={idl_d[0],is_idl};
        end
    end

    // A 16-byte block and its four-byte prefix both end on beat boundaries.
    wire os_start=start_block && header==HDR_OS;
    wire all_eios=data=={B{EIOS}};
    wire fourth=run==3 && pos==P'(4/B-1) && all_eios && (B==4 ? os_start : !start_block);
    assign done=enable && step && (gen<3 ? |legacy_done : fourth);

    always_ff @(posedge clk) begin
        if (!rst_n || !enable) begin
            run<=0; pos<=0; comma<=0; idl<=0; groups<=0;
        end else if (step) begin
            if (gen<3) begin
                comma<=comma_d; idl<=idl_d; groups<=groups_d;
            end else if (os_start && all_eios) begin
                pos<=1;
                if (pos!=0) run<=0;
            end else if (!start_block && pos!=0 && all_eios) begin
                pos<=pos+1'b1;
                if (&pos) run<=run+1'b1;
            end else begin
                pos<=0; run<=0;
            end
        end
    end
endmodule
