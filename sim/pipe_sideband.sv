// Model the PHY side of a lane's PIPE message bus. Handle committed
// register groups, return FOM and acknowledge margin start/change/stop.
module pipe_sideband(
    input logic clk, rst_n,
    input logic [7:0] m2p,
    output logic [7:0] p2m
);
    bit [1:0] phase;
    bit [11:0] addr;
    bit commit, ack, fom, report, clear, waiting;
    bit [7:0] control0, control1, old0, old1;
    bit [3:0] left;
    bit [71:0] response;
    wire [7:0] next0=addr==0 ? m2p : control0;
    wire [7:0] next1=addr==1 ? m2p : control1;
    always @(posedge clk) begin
        if (!rst_n) begin
            phase<=0; ack<=0; fom<=0; report<=0; clear<=0; waiting<=0;
            left<=0; p2m<=0; control0<=0; control1<=0; old0<=0; old1<=0;
        end else begin
            case (phase)
                0: if (m2p[7:4]==1 || m2p[7:4]==2) begin
                    commit<=m2p[7:4]==2; addr[11:8]<=m2p[3:0]; phase<=1;
                end else if (m2p==8'h50) waiting<=0;
                1: begin addr[7:0]<=m2p; phase<=2; end
                2: begin
                    phase<=0;
                    if (addr==0) control0<=m2p;
                    if (addr==1) control1<=m2p;
                    if (commit) begin
                        ack<=1;
                        if (addr==6 && m2p[0]) fom<=1;
                        if (addr<=1) begin
                            old0<=next0; old1<=next1;
                            if (next0[0]!=old0[0] || next1!=old1) report<=1;
                            else if (next0[2]) clear<=1;
                        end
                    end
                end
            endcase
            p2m<=0;
            if (left!=0) begin
                p2m<=response[7:0]; response<=response>>8; left<=left-1'b1;
            end else if (ack) begin p2m<=8'h50; ack<=0; end
            else if (!waiting && (fom || clear || report)) begin
                waiting<=1;
                if (fom) begin
                    response<=24'hc80a20; left<=3; fom<=0;
                end else if (report) begin
                    response<=72'h010020_000210_000110; left<=9; report<=0;
                end else begin
                    response<=48'h000220_000110; left<=6; clear<=0;
                end
            end
        end
    end
endmodule
