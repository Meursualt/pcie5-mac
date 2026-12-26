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
    logic [1:0] run, run_d, idle_symbols, match_d;
    logic [4:0] pos, pos_d;
    always @* begin : scan
        logic [7:0] sym;
        logic com;
        run_d=run; match_d=idle_symbols; pos_d=pos; done=0;
        for (int i=0;i<B;i++) begin
            sym=data[8*i+:8]; com=data_k[i] && sym==COM;
            if (enable && step) begin
                if (gen<3) begin
                    if (pos_d==0) begin
                        if (com) pos_d=1;
                        else run_d=0;
                        match_d=0;
                    end else begin
                        if (data_k[i] && sym==IDL) match_d=match_d+1'b1;
                        if (pos_d==3) begin
                            if (match_d>=2) begin
                                if (run_d==3 || gen==1) done=1;
                                run_d=run_d+1'b1;
                                pos_d=0;
                            end else begin run_d=0; pos_d=5'(com); end
                            match_d=0;
                        end else pos_d=pos_d+1'b1;
                    end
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
        if (!rst_n || !enable) begin run<=0; idle_symbols<=0; pos<=0; end
        else if (step) begin run<=run_d; idle_symbols<=match_d; pos<=pos_d; end
    end
endmodule
