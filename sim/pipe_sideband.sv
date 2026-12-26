// Model the PHY side of a lane's PIPE message bus. Handle committed
// register groups, return FOM and acknowledge margin start/change/stop.
module pipe_sideband #(parameter int REJECT_EVALS=0) (
    input logic clk, rst_n, link_up,
    input logic [2:0] gen,
    input logic [7:0] m2p,
    output logic [7:0] p2m,
    output logic polarity
);
    bit [1:0] phase;
    bit [1:0] group;
    bit [11:0] addr;
    bit commit, ack, fom, report, clear, waiting;
    bit [7:0] control0, control1, old0, old1;
    bit [3:0] left;
    bit [71:0] response;
    int evaluations[3:5];
    bit [17:0] taps;
    bit evaluating;
    // Model the full 20-PCLK polarity correction delay (PIPE 5.1 §8.17).
    bit polarity_request;
    bit [19:0] polarity_pipe;
    assign polarity=polarity_pipe[19];
    wire [7:0] next0=addr==0 ? m2p : control0;
    wire [7:0] next1=addr==1 ? m2p : control1;
    always @(posedge clk) begin
        if (!rst_n || !link_up)
            for (int g=3;g<=5;g++) evaluations[g]<=0;
        if (!rst_n) begin
            phase<=0; ack<=0; fom<=0; report<=0; clear<=0; waiting<=0;
            group<=0; taps<=1; evaluating<=0;
            polarity_request<=0; polarity_pipe<=0;
            left<=0; p2m<=0; control0<=0; control1<=0; old0<=0; old1<=0;
        end else begin
            polarity_pipe<={polarity_pipe[18:0],polarity_request};
            case (phase)
                0: if (m2p[7:4]==1 || m2p[7:4]==2) begin
                    commit<=m2p[7:4]==2; addr[11:8]<=m2p[3:0]; phase<=1;
                end else if (m2p==8'h50) waiting<=0;
                1: begin addr[7:0]<=m2p; phase<=2; end
                2: begin
                    phase<=0;
                    if (addr==0) control0<=m2p;
                    if (addr==1) control1<=m2p;
                    if (addr==12'h402) taps[5:0]<=m2p[5:0];
                    if (addr==12'h403) taps[11:6]<=m2p[5:0];
                    if (addr==12'h404) taps[17:12]<=m2p[5:0];
                    if (addr<=1 && !commit) group[addr[0]]<=1;
                    if (commit) begin
                        group<=0;
                        ack<=1;
                        if (addr==3) polarity_request<=m2p[1];
                        if (addr==6) begin
                            evaluating<=m2p[0];
                            if (m2p[0]) begin
                                if (evaluating || !m2p[1]) $fatal(1,"missing evaluation handshake");
                                if (gen<3 || !link_up) $fatal(1,"FOM outside high-speed link training");
                                fom<=1; evaluations[gen]<=evaluations[gen]+1;
                            end
                        end
                        if (addr<=1) begin
                            old0<=next0; old1<=next1;
                            if (next0[0]!=old0[0] || next1!=old1) begin
                                if (next0[0]!=old0[0] ? (addr!=0 || group!=2) :
                                    (addr!=1 || group!=1)) $fatal(1,"margin commit order");
                                if (next0[0] && next0[3:2]!=3) $fatal(1,"counters not cleared");
                                if (!next0[0] && next0!=0) $fatal(1,"stop controls");
                                report<=1;
                            end else if (next0[2]) begin
                                if (addr!=0 || group!=0 || next0[3]) $fatal(1,"error clear group");
                                clear<=1;
                            end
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
                    response<=(evaluations[gen]<=REJECT_EVALS) ? 24'h000a20 : 24'hc80a20;
                    left<=3; fom<=0;
                end else if (report) begin
                    response<=72'h010020_000210_000110; left<=9; report<=0;
                end else begin
                    response<=48'h000220_000110; left<=6; clear<=0;
                end
            end
        end
    end
endmodule
