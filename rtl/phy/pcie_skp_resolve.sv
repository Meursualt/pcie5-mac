// Original PIPE 5.1 8.14. The status identifies a word, not a byte.
// When several COMs share a removal report, retain the possible ordered
// set until its symbols arrive. Other traffic can pass straight through.
module pcie_skp_resolve #(
    parameter int W=32
) (
    input  logic clk, rst_n, legacy, rx_valid, rx_data_valid,
    input  logic [W-1:0] rx_data,
    input  logic [W/8-1:0] rx_k,
    input  logic [2:0] rx_status,
    input  logic before_data, compare_lane, reference_done, reference_valid, lane_zero,
    input  logic [3:0] reference_head,
    input  logic [63:0] markers,
    input  logic [6:0] space, reference_space,
    output logic locked, valid, extended, overflow,
    output logic [3:0] train_head, // shareable, prior word retired, prefix count
    output logic [W-1:0] raw,
    output logic [W/8-1:0] keys, shortened,
    output logic [2:0] status
);
    import pcie_pkg::*;
    localparam int B=W/8;
    function automatic logic [B-1:0] match_k(input logic [W-1:0] data,
                                            input logic [B-1:0] k, input logic [7:0] sym);
        for (int j=0;j<B;j++) match_k[j]=k[j] && data[j*8+:8]==sym;
    endfunction
    wire [B-1:0] commas=match_k(rx_data,rx_k,COM);
    wire [B-1:0] direct=legacy && rx_status==3'b010 ? commas : '0;
    if (B==1) begin : serial
        assign {locked,valid,raw,keys,status}={rx_valid,rx_valid && rx_data_valid,rx_data,legacy ? rx_k : B'(0),rx_status};
        assign shortened=direct;
        assign overflow=0;
        assign train_head=0;
    end else begin : parallel
        // Include the next sixteen symbols, with room for the same
        // 64-symbol per-lane skew as the data queues. A lost lock is
        // queued as a separator. Gaps in RxDataValid consume no space.
        localparam int D=64/B, A=16/B+1, T=W+B+4, S=$clog2(D);
        logic [T-1:0] q[0:D-1], result;
        logic [S:0] count;
        logic previous, pending;
        logic [B-1:0] resolved;
        wire [T-1:0] incoming={rx_valid,rx_status,rx_k,rx_data};
        wire accept=rx_valid ? rx_data_valid : previous;
        wire [3:0] hits=4'(commas);
        wire multiple=(&hits[1:0]) || (&hits[3:2]) || ((|hits[1:0]) && (|hits[3:2]));
        // Before data, short training sets cannot accumulate
        // a second SKP interval. COM SKP COM Link starts a training set.
        // Two explicit COM SKP pairs also need no lookahead (4.2.7.3).
        wire [3:0] skips=4'(match_k(rx_data,rx_k,SKP));
        wire known=hits[0] && skips[1] && hits[2] && (skips[3] || (before_data && !rx_k[B-1]));
        wire start=rx_valid && rx_status==3'b010 && multiple && !known;
        wire bypass=!legacy || (count==0 && !pending && !start);
        wire take=accept && !bypass;
        // Looking beyond the head implies a non-empty FIFO, so
        // readiness here is independent of direct-path classification.
        wire offer=legacy && accept;

        wire [A*W-1:0] window;
        wire [A*B-1:0] flags;
        wire [A-1:0] lost;
        // Four following symbols settle EIOS. Eight include the first
        // two fixed TS identifiers. Look further only for a possible TS.
        localparam int H=4/B;
        wire prefix_ready=count>(S+1)'(H) || (count==(S+1)'(H) && offer);
        wire ids_ready=count>(S+1)'(2*H) || (count==(S+1)'(2*H) && offer);
        wire arriving=count==(S+1)'(A-1) && offer;
        for (genvar j=0;j<A;j++) begin : look
            wire use_input=(j==H || j==2*H || j==A-1) && offer && count==(S+1)'(j);
            wire [T-1:0] word=use_input ? incoming : q[j];
            assign window[j*W+:W]=word[W-1:0];
            assign flags[j*B+:B]=word[W+:B];
            assign lost[j]=(count>j || use_input) && !word[T-1];
        end
        wire [B-1:0] com=match_k(window[W-1:0],flags[B-1:0],COM);
        wire [B-1:0] skp=match_k(window[W-1:0],flags[B-1:0],SKP);
        wire remove_one=q[0][T-1] && q[0][W+B+:3]==3'b010;
        wire ambiguous=remove_one && |(com & (com-1'b1));
        wire complete=count>=(S+1)'(A) || arriving || |lost;
        wire [B-1:0] bare, undecided, candidate, suspect, possible, short_com;
        // Only a positive lead of 1..14 can require a marker
        // search while waiting. Share those prefixes across COMs.
        wire [15:0] recent_hit;
        assign recent_hit[0]=0;
        assign recent_hit[15]=0;
        for (genvar n=1;n<15;n++) assign recent_hit[n]=|markers[63-:n];
        wire [1:0] offset[0:B-1];
        for (genvar j=0;j<B;j++) begin : position
            wire [127:0] item=window[8*j+:128];
            wire [15:0] k=flags[j+:16];
            wire [7:0] first=item[15:8], id=item[63:56];
            // K.SDP instead of Link Number can mimic a packet start.
            // Only x16 can follow this DLLP with a TLP on the same row.
            assign suspect[j]=k[1] && first==SDP;
            wire fields=&{|{!k[1],first==PAD,suspect[j]},!k[2] || item[23:16]==PAD,!(|k[4:3])};
            wire ids=&{!(|k[8:5]),|{id==TS1_ID,id==TS2_ID,id==~TS1_ID,id==~TS2_ID},
                       item[71:64]==id,item[55:48]==id || (item[55] ^ id[7])};
            assign possible[j]=&{com[j],fields,!ids_ready || ids};
            wire train=!(|lost[(j+15)/B:0]) && fields && ids && !(|k[15:9]) && item[127:72]=={7{id}};
            wire ordered=k[1] && |{first==SKP,first==EIE,first==IDL,first==FTS};
            wire previous_com=|(com & B'((1<<j)-1));
            wire next_com=k[1] && first==COM;
            wire separate=&{next_com,(!previous_com || (&{k[4],item[39:32]==IDL}))};
            wire idle_tail=&{k[2],k[3],item[31:16]=={2{IDL}}};
            // A legal data stripe can look like a TS. Use the actual
            // packet starts at corresponding positions on lane zero.
            wire [7:0] prefix=8'($countones(~(com | skp) & B'((1<<j)-1)));
            wire [7:0] distance=8'(space)-reference_space-prefix;
            // For the suspect DLLP, lane eight must carry STP here.
            wire consult=compare_lane && (lane_zero==suspect[j]);
            // Lane zero checks lane eight for a concurrent STP. Other
            // lanes can stop waiting as soon as lane zero is collecting
            // an ordered set in this column, before the full TS arrives.
            wire different=!reference_head[3] || distance!= -8'(reference_head[2:0]);
            assign offset[j]=prefix[1:0];
            wire [14:0] starts=15'(markers>>6'(-distance));
            wire packet=consult && !distance[7] && distance!=0 &&
                        (lane_zero ? starts[0] : |starts);
            assign candidate[j]=com[j] && train;
            wire recent=consult && !distance[7] && recent_hit[distance[3:0]];
            assign undecided[j]=&{candidate[j],consult,!recent,different,!reference_done,
                                  distance[7] || distance<(lane_zero ? 1 : 15)};
            assign short_com[j]=&{com[j],!ordered,|{separate,!idle_tail,lost[(j+3)/B:0]}};
            assign bare[j]=short_com[j] && (!train || packet);
        end
        // Match the candidate's column, including preceding data bytes.
        // In that column lane eight cannot also supply a packet start.
        always @* begin
            train_head=0;
            // A possible SDP on lane zero still needs lane eight.
            // Only signal a stopped source after the prior word retires.
            if (ambiguous && complete)
                for (int j=0;j<B;j++) if (candidate[j])
                    train_head={!lane_zero || !suspect[j],!pending,offset[j]};
        end
        // The oldest word is already registered. Once no COM can
        // begin a TS, forward it without waiting for a full set or
        // another output stage. Keep a pending result ahead of it.
        wire ruled_out=&{prefix_ready,!complete,!(|possible)};
        wire head_ready=&{rx_valid,count!=0,!pending,count<=(S+1)'(2*H),!ambiguous || ruled_out};
        wire [B-1:0] normal_mask=remove_one ? com : '0;
        wire [B-1:0] local_mask=ambiguous ? short_com : normal_mask;
        // A separator behind a complete candidate must eventually
        // retire even when the other lane never established its stream.
        wire [B-1:0] waiting=undecided & {B{previous || reference_valid}};
        wire wait_more=&{ambiguous,!head_ready,|{!complete,waiting}};
        wire hold_head=count==0 || wait_more;
        wire pop=!hold_head;
        wire full=&{take,hold_head,count==(S+1)'(D)};
        always_ff @(posedge clk) overflow<=rst_n && full;
        // A full queue wraps the tail to zero. A simultaneous pop
        // puts the new word in the last slot instead.
        wire [S-1:0] tail=S'(count % (S+1)'(D));
        wire [S:0] admitted=count+(S+1)'(take);
        always_ff @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin count<=0; previous<=0; pending<=0; end
            else begin
                previous<=rx_valid;
                pending<=legacy && pop && !head_ready;
                count<=!legacy || full ? 0 : admitted-(S+1)'(pop);
            end
        end
        always_ff @(posedge clk) begin
            if (pop) begin
                result<=q[0];
                resolved<=ambiguous ? bare : normal_mask;
            end
            // Decode both insertion positions in parallel with the head decision.
            for (int j=0;j<D;j++) begin
                if (take && (pop ? tail==S'(j+1) : tail==S'(j))) q[j]<=incoming;
                else if (pop && j<D-1) q[j]<=q[j+1];
            end
        end
        wire show=legacy && (pending || head_ready);
        // Select the stored word independently of the decision to
        // release it. A stalled head has neither valid nor a loss event.
        wire stored=legacy && (pending || count!=0);
        wire [T-1:0] out=pending ? result : q[0];
        assign locked=show ? out[T-1] : rx_valid || (legacy && count!=0);
        assign valid=bypass ? rx_valid && rx_data_valid : show && out[T-1];
        assign {status,raw}=stored ? {out[W+B+:3],out[W-1:0]} : {rx_status,rx_data};
        assign keys=stored ? out[W+:B] : legacy ? rx_k : '0;
        assign shortened=stored ? (pending ? resolved : local_mask) : known ? '0 : direct;
    end
    // Even with four bytes per beat the sixth SKP is in a later word.
    always_ff @(posedge clk)
        if (!rst_n || !locked) extended<=0;
        else if (valid && |match_k(raw,keys,COM)) extended<=status==3'b001;
endmodule
