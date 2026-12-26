// Three VC0 receive queues. Each NP or Completion records how many earlier
// Posted packets must retire. Newer Posted traffic can pass a blocked NP
// without making the older NP wait for the newer Posted traffic.
module pcie_rx_queues #(
    parameter int TLP_W=1184, NT=1, DEPTH=8, CPL_DEPTH=32
) (
    input  logic clk, rst_n, link_up,
    input  logic [NT-1:0] accept,
    input  logic [NT*TLP_W-1:0] packets,
    input  logic [NT*11-1:0] sizes,
    output logic [2:0] valid,
    input  logic [2:0] ready,
    output logic [3*TLP_W-1:0] data,
    output logic [32:0] dwords,
    output logic [26:0] returned,
    output logic overflow, malformed_tlp
);
    import pcie_dl_pkg::*;
    localparam int PA=$clog2(DEPTH);
    if (DEPTH<2 || (DEPTH & (DEPTH-1))!=0 || CPL_DEPTH<2 || (CPL_DEPTH & (CPL_DEPTH-1))!=0)
        initial $fatal(1,"RX queue depths must be powers of two");
    wire [2:0] pop=valid & ready;
    wire [NT-1:0] pushes[0:2];
    wire [2:0] full;
    wire [1:0] category[0:NT-1];
    wire [NT-1:0] reject;
    // Check only packets accepted after LCRC and sequence validation.
    // Only TC0 maps to an enabled VC. Unmapped or ambiguous packets
    // have no receive credits to release (sections 2.3 and 2.5.3).
    for (genvar i=0;i<NT;i++) begin : classify
        assign category[i]=(|packets[TLP_W*i+12+:3] || sizes[11*i+:11]>11'(TLP_W/32)) ? INVALID :
                           credit_class(packets[TLP_W*i+:8]);
        assign reject[i]=accept[i] && category[i]==INVALID;
    end
    assign malformed_tlp=|reject;
    wire [PA:0] posted_level;
    assign overflow=|full;
    for (genvar c=0;c<3;c++) begin : queue
        localparam int N=c==COMPLETION ? CPL_DEPTH : DEPTH;
        localparam int A=$clog2(N);
        logic [A:0] count;
        logic [A-1:0] read_ptr, write_ptr;
        logic [TLP_W+10:0] mem[0:N-1];
        logic [PA:0] prior[0:N-1];
        if (c==POSTED) assign posted_level=count;
        wire [A+1:0] level=count+$countones(pushes[c])-pop[c];
        assign full[c]=link_up && level>(A+2)'(N);
        assign valid[c]=link_up && count!=0 && (c==POSTED || prior[read_ptr]==0);
        assign {dwords[c*11+:11],data[c*TLP_W+:TLP_W]}=mem[read_ptr];
        assign returned[9*c+:9]=data_credits(data[c*TLP_W+:32]);
        wire [A-1:0] dest[0:NT-1];
        for (genvar i=0;i<NT;i++) begin : position
            assign pushes[c][i]=accept[i] && category[i]==c;
            assign dest[i]=write_ptr+A'($countones(pushes[c] & NT'((1<<i)-1)));
        end
        always_ff @(posedge clk) begin
            if (!rst_n || !link_up) begin
                count<=0; read_ptr<=0; write_ptr<=0;
            end else if (!full[c]) begin
                count<=level[A:0];
                if (pop[c]) read_ptr<=read_ptr+1'b1;
                write_ptr<=write_ptr+A'($countones(pushes[c]));
                if (c!=POSTED && pop[POSTED])
                    for (int j=0;j<N;j++)
                        if (prior[j]!=0) prior[j]<=prior[j]-1'b1;
                for (int i=0;i<NT;i++) begin
                    if (pushes[c][i]) begin
                        mem[dest[i]]<={sizes[11*i+:11],packets[TLP_W*i+:TLP_W]};
                        if (c!=POSTED)
                            prior[dest[i]]<=posted_level-pop[POSTED]+
                                $countones(pushes[POSTED] & NT'((1<<i)-1));
                    end
                end
            end
        end
    end
endmodule
