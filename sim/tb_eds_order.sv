// A prohibited Ordered Set must not overtake the block ending in EDS.
// With x16 W32 the last beat commits two TLPs, a nullification and one DLLP.
module tb_eds_order #(parameter int W=32, G=5, parameter bit REVERSE=0, PRECODE=0);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    localparam int B=W/8, WORDS=16/B, NT=(16*B+19)/20, ND=2*B;
    bit clk, rst_n;
    bit [4:0] link_width;
    bit [15:0] step, first;
    bit [31:0] headers;
    bit [16*W-1:0] plain;
    wire [15:0] active=16'((1<<link_width)-1);
    wire [15:0] lane_error;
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
    always #5 clk=!clk;
    for (genvar l=0;l<16;l++) begin : lane
        assign seeds[3*l+:3]=REVERSE ? 3'(link_width-1-l) : 3'(l);
        pcie_lane_codec #(.PIPE_WIDTH(W)) encode(.clk,.rst_n,.idle(1'b0),.step(step[l]),.gen(3'(G)),
            .seed_index(seeds[3*l+:3]),.disable_scramble(1'b0),.precode(PRECODE),.clear_parity(1'b0),.skp_check(4'b0),
            .start_block(first[l]),.header(headers[2*l+:2]),.data_k(B'(0)),
            .data_in(plain[W*l+:W]),.controls({B'(0),plain[W*l+:W]}),
            .data_out(encoded[W*l+:W]));
    end
    pcie_phy_rx #(.LANES(16),.PIPE_WIDTH(W)) phy(.clk,.rst_n,.gen(3'(G)),.state(pcie_pkg::L0),
        .disable_scramble(1'b0),.precode(PRECODE),.check_pattern(1'b0),.seed_index(seeds),
        .rx_valid(active),.rx_data_valid(step),.rx_start_block(first),.rx_header(headers),
        .rx_elec_idle(16'd0),.rx_status(48'd0),.rx_data(encoded),.rx_k((16*B)'(0)),.active,
        .link_width,.lane_base(4'd0),.reversed(REVERSE),.clear_runs(1'b0),.capture_data(rst_n),
        .framing_error,.lane_error,.stream_data(data),.stream_k(data_k),.stream_valid(valid),
        .block_start,.os_boundary,.rx_error);
    pcie_rx_framer #(.LANES(16),.PIPE_WIDTH(W)) parse(.clk,.rst_n,.clear(rx_error),.legacy(1'b0),
        .link_width,.valid,.block_start,.os_boundary,.data,.data_k,.tlp_valid,.bad_tlp(corrupt),
        .seq,.dllp_valid,.dllp,.bad_dllp,.framing_error,.stream_end,.receiving_tlp,.interrupted_tlp);
    pcie_sequence_rx #(.NT(NT)) check_seq(.clk,.rst_n,.link_up(rst_n),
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
    int packets, controls, errors, endings, naks;
    bit [15:0] lanes;
    always @(posedge clk) begin
        if (!rst_n) begin packets=0; controls=0; errors=0; endings=0; naks=0; lanes=0; end
        else begin
            if (valid && data_k!=='0) $fatal(1,"K code on data beat");
            if (bad_dllp || bad_tlp || |corrupt) $fatal(1,"integrity");
            if (ack_valid && ack_dllp[7:0]==NAK) naks++;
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
                       input bit damaged=0, missing_eds=0);
        int x, words;
        bit [127:0] os;
        link_width=width; words=256/(B*width);
        bytes[8*252+:32]=missing_eds ? 0 : EDS_TOKEN;
        rst_n=0; step=0; repeat(2) @(negedge clk); rst_n=1;
        for (int cycle=0;cycle<2*WORDS+words+gap+skew;cycle++) begin
            step=0; first=0; headers=0; plain=0;
            for (int l=0;l<width;l++) begin
                x=cycle-((l!=0) ? skew : 0);
                if (x<0 || (x>=WORDS+words && x<WORDS+words+gap) || x>=2*WORDS+words+gap) continue;
                step[l]=1;
                if (x<WORDS || x>=WORDS+words) begin
                    os=x<WORDS ? sds_pattern(3'(G)) : faulty[l] ? FTS_PATTERN ^ 128'(damaged) : exit_pattern(3'(G));
                    if (x>=WORDS) x-=WORDS+words+gap;
                    first[l]=x==0; headers[2*l+:2]=HDR_OS;
                    plain[W*l+:W]=os[W*x+:W];
                end else begin
                    first[l]=x%WORDS==0; headers[2*l+:2]=HDR_DATA;
                    for (int j=0;j<B;j++)
                        plain[W*l+8*j+:8]=bytes[8*((B*(x-WORDS)+j)*width+(REVERSE ? width-1-l : l))+:8];
                end
            end
            @(negedge clk);
        end
        step=0; repeat(4) @(negedge clk);
        if (packets!=2 || controls!=1 || endings!=!missing_eds || errors!=((|faulty) || missing_eds) || naks || lanes!==faulty)
            $fatal(1,"x%0d gap=%0d skew=%0d TLP=%0d DLLP=%0d EDS=%0d errors=%0d NAK=%0d lanes=%h expected=%h",
                   width,gap,skew,packets,controls,endings,errors,naks,lanes,faulty);
    endtask
    initial begin
        bytes[8*176+:608]={32'd0,dllp_crc(ACK0),ACK0,SDP_TOKEN,EDB_TOKEN,
                           request(2,1),request(1,0),request(0,0)};
        for (int n=16;n>=1;n/=2) begin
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
        $display("PASS Gen%0d W%0d x16 to x1 reverse=%b precoding=%b: TLP, EDB, DLLP and EDS",G,W,REVERSE,PRECODE);
        $finish;
    end
endmodule
