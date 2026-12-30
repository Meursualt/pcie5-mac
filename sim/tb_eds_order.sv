// A prohibited Ordered Set must not overtake the block ending in EDS.
// With x16 W32 the last beat commits two TLPs, a nullification and one DLLP.
module tb_eds_order #(parameter int W=32, G=5, parameter bit REVERSE=0, PRECODE=0, SKP_DAMAGE=0);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    localparam int B=W/8, WORDS=16/B, NT=(16*B+19)/20, ND=2*B;
    localparam int RETRAIN=1, OVERFLOW=2, CUT_DATA=3, CUT_OS=4, LOST=5, LEAVE=6,
                   LATE_OVER=7, LATE_UNDER=8, FLUSH=9, SAVED=10;
    bit clk, rst_n, retraining;
    wire capture_data=rst_n && !retraining;
    bit [47:0] rx_status;
    bit [15:0] lost_lane;
    bit exiting;
    wire [5:0] state=retraining ? pcie_pkg::RC_LOCK : exiting ? pcie_pkg::RC_EXIT : pcie_pkg::L0;
    bit [4:0] link_width;
    bit [15:0] step, first;
    bit [31:0] headers;
    bit [16*W-1:0] plain;
    wire [15:0] active=16'((1<<link_width)-1);
    wire [15:0] lane_error, os_valid;
    wire [63:0] os_kind, os_tail;
    wire [16*W-1:0] encoded, data;
    wire [16*B-1:0] data_k;
    wire [47:0] seeds;
    wire [12*NT-1:0] seq;
    wire valid, block_start, os_boundary, rx_error, framing_error, stream_end;
    wire interrupted_tlp, receiving_tlp, bad_dllp, ack_valid, bad_tlp;
    wire [31:0] ack_dllp;
    wire [NT-1:0] tlp_valid, corrupt, accept;
    wire [ND-1:0] dllp_valid;
    wire [32*ND-1:0] dllp;
    wire [16*128-1:0] skip;
    always #5 clk=!clk;
    for (genvar l=0;l<16;l++) begin : lane
        wire [22:0] lfsr;
        wire parity;
        pcie_os_tx skp(.gen(3'(G)),.kind(pcie_pkg::OS_SKP),.lfsr,.parity,.after_data(1'b1),
            .link_id(8'd0),.lane_id(8'd0),.n_fts(8'd0),.rates(8'd0),.control(8'd0),.pad_link('0),.pad_lane('0),
            .eq(31'd0),.margin(15'd0),.symbols(skip[128*l+:128]),.data_k());
        assign seeds[3*l+:3]=REVERSE ? 3'(link_width-1-l) : 3'(l);
        pcie_lane_codec #(.PIPE_WIDTH(W)) encode(.shortened('0),.clk,.rst_n,.idle(1'b0),.step(step[l]),.gen(3'(G)),
            .seed_index(seeds[3*l+:3]),.disable_scramble(1'b0),.precode(PRECODE),.clear_parity(1'b0),.skp_check(4'b0),
            .start_block(first[l]),.header(headers[2*l+:2]),.data_k(B'(0)),
            .data_in(plain[W*l+:W]),.controls({B'(0),plain[W*l+:W]}),
            .lfsr,.parity,.data_out(encoded[W*l+:W]));
    end
    pcie_phy_rx #(.LANES(16),.PIPE_WIDTH(W)) phy(.clk,.rst_n,.gen(3'(G)),.state,
        .disable_scramble(1'b0),.precode(PRECODE),.check_pattern(1'b0),.seed_index(seeds),
        .rx_valid(active & ~lost_lane),.rx_data_valid(step),.rx_start_block(first),.rx_header(headers),
        .rx_status,.rx_data(encoded),.rx_k((16*B)'(0)),.active,
        .link_width,.lane_base(4'd0),.reversed(REVERSE),.clear_runs(1'b0),.capture_data,
        .framing_error,.lane_error,.os_valid,.os_kind,.os_tail,.stream_data(data),.stream_k(data_k),.stream_valid(valid),
        .block_start,.os_boundary,.rx_error);
    pcie_rx_framer #(.LANES(16),.PIPE_WIDTH(W)) parse(.clk,.rst_n,.clear(!capture_data || rx_error),.legacy(1'b0),
        .link_width,.valid,.block_start,.os_boundary,.data,.data_k,.tlp_valid,.bad_tlp(corrupt),
        .seq,.dllp_valid,.dllp,.bad_dllp,.framing_error,.stream_end,.receiving_tlp,.interrupted_tlp);
    pcie_sequence_rx #(.NT(NT)) check_seq(.clk,.rst_n,.merge_ack(1'b0),.link_up(rst_n),
        .receiver_error((rx_error && receiving_tlp) || interrupted_tlp),.ack_grant(ack_valid),
        .valid(tlp_valid),.corrupt,.seq,.accept,.ack_valid,.bad_tlp,.ack_dllp);

    localparam logic [31:0] ACK0=32'd0;
    bit [2047:0] bytes;
    function automatic logic [159:0] request(input logic [11:0] n, input bit cancel);
        logic [95:0] body;
        logic [31:0] c;
        body=96'h00100000_0f563412_01000000;
        c=seq_crc(n);
        for (int b=0;b<12;b++) c=crc_byte(c,body[8*b+:8]);
        return {cancel ? c : ~c,body,stp_token(5,n)};
    endfunction
    int packets, controls, errors, endings, naks, beats, markers;
    bit [15:0] lanes, eios;
    always @(posedge clk) begin
        if (!rst_n) begin packets=0; controls=0; errors=0; endings=0; naks=0; lanes=0; eios=0; beats=0; markers=0; end
        else begin
            if (valid) beats++;
            if (os_boundary) markers++;
            if (valid && data_k!=='0) $fatal(1,"K code on data beat");
            if (bad_dllp || bad_tlp || |corrupt) $fatal(1,"integrity");
            if (ack_valid && ack_dllp[7:0]==NAK) naks++;
            for (int i=0;i<16;i++)
                if (os_valid[i] && (os_kind[4*i+:4]==OS_EIOS || os_tail[4*i+:4]==OS_EIOS)) eios[i]=1;
            if (|rx_status && !exiting && !rx_error) $fatal(1,"PIPE overflow was deferred");
            if (rx_error) errors++;
            if (framing_error) errors++;
            lanes|=lane_error;
            if (stream_end) endings++;
            for (int i=0;i<NT;i++) if (accept[i]) begin
                if (seq[12*i+:12]!==12'(packets)) $fatal(1,"sequence");
                packets++;
            end
            for (int i=0;i<ND;i++) if (dllp_valid[i]) begin
                if (dllp[32*i+:32]!==ACK0) $fatal(1,"DLLP");
                controls++;
            end
        end
    end
    task automatic run(input int width, gap, skew, input bit [15:0] faulty,
                       input bit damaged=0, missing_eds=0, input int corrupt_skp=0, interrupt=0, input bit late_cut=0);
        int x, words, bad_byte;
        bit late_buffer, leave, flush_case;
        bit [127:0] os;
        late_buffer=interrupt==LATE_OVER || interrupt==LATE_UNDER;
        flush_case=interrupt==FLUSH || interrupt==SAVED;
        leave=interrupt==LEAVE || late_cut || late_buffer || flush_case;
        link_width=width; words=256/(B*width);
        bytes[8*252+:32]=missing_eds ? 0 : EDS_TOKEN;
        rst_n=0; step=0; repeat(2) @(negedge clk); rst_n=1;
        for (int cycle=0;cycle<2*WORDS+words+gap+skew;cycle++) begin
            step=0; first=0; headers=0; plain=0; rx_status=0;
            lost_lane=(interrupt==LOST && cycle==WORDS+words+gap+skew-1) ? 16'd2 : 0;
            if (leave && errors) exiting=1;
            if (flush_case) begin
                // Lane 0 clears the queue on the header or one beat later.
                if (cycle==WORDS+words+gap+int'(interrupt==SAVED)) rx_status[2:0]=3'b101;
                if (damaged && cycle==WORDS+words+gap+8/B) rx_status[5:3]=3'b110;
            end
            if (late_buffer && cycle==WORDS+words+gap+skew+12/B) begin
                if (!exiting) $fatal(1,"buffer error before RC_EXIT");
                rx_status[5:3]=interrupt==LATE_OVER ? 3'b101 : 3'b110;
            end
            if (cycle==WORDS+words+gap+corrupt_skp/B+2) begin
                // Interrupt after the physical error and before marker retirement.
                if ((interrupt==OVERFLOW || interrupt==RETRAIN) && lanes!=1) $fatal(1,"no leading lane error");
                if (interrupt==RETRAIN) retraining=1;
                if (interrupt==OVERFLOW) rx_status[5:3]=3'b101;
            end
            for (int l=0;l<width;l++) begin
                x=cycle-((l!=0) ? skew : 0);
                if (x<0 || (x>=WORDS+words && x<WORDS+words+gap) || x>=2*WORDS+words+gap) continue;
                step[l]=1;
                if (x<WORDS || x>=WORDS+words) begin
                    os=x<WORDS ? sds_pattern(3'(G)) : faulty[l] ? FTS_PATTERN ^ 128'(damaged) : exit_pattern(3'(G));
                    if (x>=WORDS) begin
                        x-=WORDS+words+gap;
                        if (corrupt_skp!=0) begin
                            os=skip[128*l+:128];
                            bad_byte=corrupt_skp;
                            if (l==1 && interrupt==LEAVE) bad_byte=11;
                            if (l==1 && (late_cut || late_buffer)) bad_byte=0;
                            if (flush_case && l==1 && !damaged) os[64]=~os[64];
                            if (faulty[l] && bad_byte>0) os[8*bad_byte]=~os[8*bad_byte];
                        end
                    end
                    first[l]=x==0; headers[2*l+:2]=HDR_OS;
                    plain[W*l+:W]=os[W*x+:W];
                    if ((interrupt==CUT_DATA || interrupt==CUT_OS) && cycle>=WORDS+words &&
                        (!late_cut || l==1) && x>=(late_cut ? 12/B : 4/B)) begin
                        first[l]=x==(late_cut ? 12/B : 4/B);
                        if (late_cut && first[l] && !exiting) $fatal(1,"header before RC_EXIT");
                        headers[2*l+:2]=interrupt==CUT_OS ? HDR_OS : HDR_DATA;
                        plain[W*l+:W]=interrupt==CUT_OS ? {B{EIOS}} : '0;
                    end
                end else begin
                    first[l]=x%WORDS==0; headers[2*l+:2]=HDR_DATA;
                    for (int j=0;j<B;j++)
                        plain[W*l+8*j+:8]=bytes[8*((B*(x-WORDS)+j)*width+(REVERSE ? width-1-l : l))+:8];
                end
            end
            @(negedge clk);
        end
        step=0; rx_status=0; retraining=0; repeat(4) @(negedge clk);
        if (leave && !exiting) $fatal(1,"missed Recovery exit");
        if (interrupt==CUT_OS && eios!==(late_cut ? 16'd2 : active)) $fatal(1,"EIOS lanes=%h",eios);
        exiting=0;
        if (interrupt==RETRAIN || interrupt==OVERFLOW) begin
            if (errors!=(interrupt==OVERFLOW) || lanes!==(interrupt==OVERFLOW ? 16'd3 : 16'd1))
                $fatal(1,"interrupt=%0d errors=%0d lanes=%h",interrupt,errors,lanes);
        end else if (beats!=words || markers!=((interrupt==LOST || flush_case) ? 0 : 1) ||
                     packets!=2 || controls!=1 || endings!=!missing_eds ||
                     errors!=((|faulty) || missing_eds) || naks || lanes!==faulty)
            $fatal(1,"x%0d action=%0d beats=%0d markers=%0d gap=%0d skew=%0d TLP=%0d DLLP=%0d EDS=%0d errors=%0d NAK=%0d lanes=%h expected=%h",
                   width,interrupt,beats,markers,gap,skew,packets,controls,endings,errors,naks,lanes,faulty);
    endtask
    initial begin
        bytes[8*176+:608]={32'd0,dllp_crc(ACK0),ACK0,SDP_TOKEN,EDB_TOKEN,
                           request(2,1),request(1,0),request(0,0)};
        if (SKP_DAMAGE) begin
            // SKP Symbol 0 is intact. A later error on the leading lane
            // must retire after the preceding packets, including their EDS.
            run(16,0,12/B,1,0,0,1);
            run(8,1,12/B,1,0,0,4);
            run(4,1,4/B,1,0,0,4); // coincident with marker retirement
            run(2,0,0,1,0,0,11);  // marker already retired
            run(8,0,8/B,3,0,0,1); // second lane reports later
            run(16,0,12/B,1,0,0,1,RETRAIN);
            run(16,0,12/B,1,0,0,1,OVERFLOW);
            run(4,1,8/B,1,0,1,1);
            run(16,0,8/B,0,0,0,1);

            // A fresh header interrupts the SKP after four symbols.
            run(4,0,0,15,0,0,-1,CUT_DATA);
            run(16,0,12/B,16'hffff,0,0,-1,CUT_OS);
            run(2,1,8/B,1,0,0,1,LOST);
            run(2,0,8/B,3,0,0,1,LEAVE);

            // Lane 0 starts Recovery before Lane 1 detects its missing tail.
            run(2,0,8/B,3,0,0,1,CUT_DATA,1);
            run(2,1,8/B,3,0,0,1,CUT_OS,1);
            run(2,0,8/B,3,0,0,1,LATE_OVER);
            run(2,1,8/B,3,0,0,1,LATE_UNDER);

            // Only a marker accepted before the flush owns a late error.
            for (int i=0;i<2;i++) begin
                run(2,2,0,1,i[0],0,-1,FLUSH);
                run(2,2,0,3,i[0],0,-1,SAVED);
            end
        end else for (int n=16;n>=1;n/=2) begin
            // Without EDS, the marker already causes a framing error.
            run(n,0,0,1,0,1);
            run(n,0,0,1,1,1);
            run(n,0,0,1,1);
            if (n>1) run(n,0,5,1,1);
            run(n,0,0,0);
            run(n,1,0,(1<<n)-1);
            run(n,0,0,(1<<n)-1);
            if (n>1) begin
                run(n,0,2,1<<(n-1));
                run(n,0,5,1);
            end
        end
        $display("PASS Gen%0d W%0d reverse=%b precoding=%b SKP damage=%b: TLP, EDB, DLLP and EDS",
                 G,W,REVERSE,PRECODE,SKP_DAMAGE);
        $finish;
    end
endmodule
