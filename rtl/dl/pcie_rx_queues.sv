// NP waits here for earlier Posted packets. A Completion carries the
// same dependency to the requester so it can validate the reply now.
module pcie_rx_queues #(
    parameter int TLP_W=1184, NT=1, DEPTH=8, CPL_DEPTH=32, POST_CFG_W=1,
    parameter bit ROOT_PORT=0
) (
    input  logic clk, rst_n, link_up,
    input  logic [NT-1:0] accept,
    input  logic [NT*TLP_W-1:0] packets,
    input  logic [NT*11-1:0] sizes,
    input  logic [POST_CFG_W-1:0] posted_cfg,
    output logic [POST_CFG_W-1:0] rx_posted_cfg,
    output logic [2:1] rx_oversize,
    output logic [2:0] valid,
    input  logic [2:0] ready,
    output logic [3*TLP_W-1:0] data,
    output logic [32:0] dwords,
    output logic [26:0] returned,
    output logic [$clog2(CPL_DEPTH):0] rx_cpl_level,
    output logic [$clog2(DEPTH):0] rx_cpl_prior,
    output logic rx_np_master, old_post, posted_full, overflow, malformed_tlp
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
    // The Posted policy starts with MPS. Only a variable-MPS receiver
    // needs to remember the size check for its NP and Completion slots.
    localparam bit VARIABLE_MPS=TLP_W>8*(128+20) && POST_CFG_W>=3;
    wire [NT-1:0] oversize;
    // Check only packets accepted after LCRC and sequence validation.
    // With no VC Capability, all inbound TCs share VC0 (Base 5.0 section 2.5).
    // The Transaction Layer checks TC restrictions by packet type.
    for (genvar i=0;i<NT;i++) begin : classify
        if (VARIABLE_MPS)
            assign oversize[i]=data_credits(packets[TLP_W*i+:32])>(9'd8<<posted_cfg[POST_CFG_W-1-:3]);
        else assign oversize[i]=0;
        assign category[i]=sizes[11*i+:11]>11'(TLP_W/32) ? INVALID :
                           credit_class(packets[TLP_W*i+:8]);
        assign reject[i]=accept[i] && category[i]==INVALID;
    end
    assign malformed_tlp=|reject;
    wire [PA:0] posted_level;
    assign overflow=link_up && |full;
    for (genvar c=0;c<3;c++) begin : queue
        // One extra RP slot permits another link to start even if
        // every previously advertised Posted header is still in use.
        localparam bit KEEP=ROOT_PORT && c==POSTED;
        localparam int N=c==COMPLETION ? CPL_DEPTH : DEPTH+int'(KEEP);
        localparam int A=$clog2(N);
        function automatic logic [A-1:0] advance(input logic [A-1:0] ptr, input logic [A:0] step);
            logic [A:0] sum;
            sum=ptr+step;
            return A'(KEEP && sum>=(A+1)'(N) ? sum-(A+1)'(N) : sum);
        endfunction
        wire live=link_up || KEEP;
        logic [A:0] count;
        logic [A-1:0] read_ptr, write_ptr;
        localparam int EXTRA=c==POSTED ? POST_CFG_W : int'(ROOT_PORT && c==NONPOSTED);
        localparam int WORD=TLP_W+11+EXTRA+int'(c!=POSTED && VARIABLE_MPS);
        logic [WORD-1:0] mem[0:N-1];
        logic [PA:0] prior[0:N-1];
        // Base 5.0 Table 7-3. Keep the RP master enable at arrival
        // even if an older Posted request delays the NP head.
        if (c==NONPOSTED) assign rx_np_master=ROOT_PORT && mem[read_ptr][TLP_W+10+EXTRA];
        if (c!=POSTED) assign rx_oversize[c]=VARIABLE_MPS && mem[read_ptr][WORD-1];
        if (c==POSTED) begin : posted
            logic [PA:0] prior_link;
            assign posted_level=(PA+1)'(count);
            assign posted_full=KEEP && count==(A+1)'(N);
            assign old_post=KEEP && (link_up ? prior_link!=0 : count!=0);
            always_ff @(posedge clk) begin
                if (!rst_n) prior_link<=0;
                else if (!link_up) prior_link<=posted_level-pop[POSTED];
                else if (pop[POSTED] && old_post) prior_link<=prior_link-1'b1;
            end
            assign rx_posted_cfg=mem[read_ptr][WORD-1:TLP_W+11];
        end
        wire [NT-1:0] offered;
        wire [A:0] space=(A+1)'(N)-count+pop[c];
        wire [A:0] added=(A+1)'($countones(pushes[c]));
        wire [A:0] next_count=count+added-pop[c];
        if (c==COMPLETION) begin
            assign rx_cpl_level=next_count;
            assign rx_cpl_prior=prior[read_ptr];
        end
        assign full[c]=|(offered & ~pushes[c]);
        assign valid[c]=live && count!=0 && (c!=NONPOSTED || prior[read_ptr]==0);
        assign {dwords[c*11+:11],data[c*TLP_W+:TLP_W]}=mem[read_ptr][TLP_W+10:0];
        assign returned[9*c+:9]=data_credits(data[c*TLP_W+:32]);
        wire [A-1:0] dest[0:NT-1];
        localparam int META=c==POSTED ? POST_CFG_W : 1+EXTRA;
        wire [META-1:0] policy[0:NT-1];
        for (genvar i=0;i<NT;i++) begin : position
            if (c==POSTED) assign policy[i]=posted_cfg;
            else if (ROOT_PORT && c==NONPOSTED) assign policy[i]={oversize[i],posted_cfg[0]};
            else assign policy[i]=oversize[i];
            // Preserve wire order through the last vacant slot, including
            // a slot retired this cycle. Discard only the excess TLPs.
            wire [31:0] rank=$countones(offered & NT'((1<<i)-1));
            assign offered[i]=link_up && accept[i] && category[i]==c;
            assign pushes[c][i]=offered[i] && rank<32'(space);
            assign dest[i]=advance(write_ptr,(A+1)'(rank));
        end
        always_ff @(posedge clk) begin
            if (!rst_n || !live) begin
                count<=0; read_ptr<=0; write_ptr<=0;
            end else begin
                count<=next_count;
                if (pop[c]) read_ptr<=advance(read_ptr,1);
                write_ptr<=advance(write_ptr,added);
                if (c!=POSTED && pop[POSTED])
                    for (int j=0;j<N;j++)
                        if (prior[j]!=0) prior[j]<=prior[j]-1'b1;
                for (int i=0;i<NT;i++) begin
                    if (pushes[c][i]) begin
                        mem[dest[i]]<=WORD'({policy[i],sizes[11*i+:11],packets[TLP_W*i+:TLP_W]});
                        if (c!=POSTED)
                            prior[dest[i]]<=posted_level-pop[POSTED]+
                                (PA+1)'($countones(pushes[POSTED] & NT'((1<<i)-1)));
                    end
                end
            end
        end
    end
endmodule
