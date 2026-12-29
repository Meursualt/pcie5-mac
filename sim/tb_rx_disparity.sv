// Inject a PIPE error while the affected lane leads its peers. A
// disparity fault preserves the bytes, a decode fault substitutes EDB.
module tb_rx_disparity #(parameter int N=1, G=1, W=8, SKEW=0, LANE=0,
                         parameter bit AFTER=0, DECODE=0, SAME=0, IN_SKP=0);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    localparam int T=1184, B=W/8, D=N*B;
    localparam bit PADDED=AFTER && SAME;
    localparam int FAULT=SAME ? (AFTER ? 24 : 0) : (AFTER ? 24 : D);
    bit clk, rst_n, capture, run, aligned;
    always #5 clk=!clk;
    bit [N-1:0] step;
    bit [D-1:0] keys;
    bit [W*N-1:0] symbols;
    bit [3*N-1:0] status;
    wire [W*N-1:0] data, tx_data;
    wire [D-1:0] data_k, tx_k;
    wire [N-1:0] lane_error;
    wire valid, block_start, os_boundary, rx_error, stream_error, framing_error, dl_up, dl_active;
    wire [2:0] rx_tlp_valid;
    wire [3*T-1:0] rx_tlp;
    wire [W*N-1:0] delayed;
    wire [D-1:0] delayed_k;
    wire [N-1:0] delayed_step;
    for (genvar l=0;l<N;l++) begin : skew
        localparam int DELAY=l==LANE ? 0 : SKEW;
        wire [W+B:0] path[0:DELAY];
        assign path[0]={step[l],keys[B*l+:B],symbols[W*l+:W]};
        for (genvar j=0;j<DELAY;j++) begin
            bit [W+B:0] q;
            always @(posedge clk) q<=aligned ? path[j] : 0;
            assign path[j+1]=q;
        end
        assign {delayed_step[l],delayed_k[B*l+:B],delayed[W*l+:W]}=path[DELAY];
    end
    pcie_phy_rx #(.LANES(N),.PIPE_WIDTH(W)) rx(
        .clk,.rst_n,.state(run ? pcie_pkg::L0 : pcie_pkg::RC_LOCK),.gen(3'(G)),
        .disable_scramble(1'b1),.precode(1'b0),.check_pattern(1'b0),.seed_index((3*N)'(0)),
        .rx_valid({N{aligned}}),.rx_data_valid(delayed_step),.rx_start_block(N'(0)),.rx_header((2*N)'(0)),
        .rx_elec_idle(N'(0)),.rx_status(status),.rx_data(delayed),.rx_k(delayed_k),
        .active({N{1'b1}}),.link_width(5'(N)),.lane_base(4'd0),.reversed(1'b0),
        .clear_runs(1'b0),.capture_data(capture),.framing_error,.lane_error,
        .stream_data(data),.stream_k(data_k),.stream_valid(valid),.block_start,.os_boundary,.rx_error,.stream_error);
    pcie_dl #(.LANES(N),.PIPE_WIDTH(W)) dl(
        .clk,.rst_n,.link_up(rst_n),.in_l0(run),.tx_hold(1'b0),.capture_data(capture),
        .gen(3'(G)),.mps(3'd0),.link_width(5'(N)),.pclk_rate(5'(G+1-$clog2(B))),.tx_data,.tx_k,
        .symbol_step(rst_n),.tx_take(run),.pause_req(1'b0),.block_offset(4'd0),
        .rx_valid(valid),.block_start,.os_boundary,.rx_error(stream_error),.rx_data(data),.rx_k(data_k),
        .link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),.dl_up,.dl_active,
        .tx_valid(3'd0),.tx_tlp((3*T)'(0)),.tx_dwords(33'd0),.posted_cfg(1'b0),.io_cfg(42'd0),
        .rx_tlp_valid,.rx_tlp,.rx_ready(3'b111),.aspm_reject(1'b0),.pm_valid(1'b0),
        .block_tlp(1'b0),.ack_only(1'b0),.pm_type(8'd0),.framing_error);

    localparam logic [159:0] BODY=PADDED ? 160'hcafe4512_12345678_00100000_ff001000_02000040 :
                                           160'h12345678_00100000_0f001000_01000040;
    localparam logic [31:0] K=PADDED ? (N==8 ? 32'hf8000001 : 32'h08000001) : 32'h00800001;
    function automatic logic [63:0] fc(input logic [1:0] phase, cls);
        logic [31:0] p;
        p=fc_packet(phase,cls,cls==2 ? 0 : 8,cls==2 ? 0 : cls==0 ? 64 : 8,0,0);
        return {END_K,dllp_crc(p),p,SDP};
    endfunction
    function automatic logic [255:0] write0();
        logic [31:0] c;
        c=seq_crc(0);
        for (int i=0;i<(PADDED ? 20 : 16);i++) c=crc_byte(c,BODY[8*i+:8]);
        if (PADDED) return {N==8 ? {4{PAD}} : 32'd0,END_K,~c,BODY,16'b0,STP};
        return {64'b0,END_K,~c,BODY[127:0],16'b0,STP};
    endfunction
    task automatic start;
        for (int t=0;t<16/B;t++) begin
            for (int l=0;l<N;l++) for (int b=0;b<B;b++) begin
                int j;
                j=t*B+b;
                step[l]=1; keys[B*l+b]=j==0;
                symbols[W*l+8*b+:8]=j==0 ? COM : j==1 ? 1 : j==2 ? l : j==3 ? 32 :
                                j==4 ? 6 : j>=6 && j<16 ? TS2_ID : 0;
            end
            @(negedge clk);
        end
        symbols=0; keys=0;
    endtask
    task automatic skip(input bit fault);
        keys='1;
        for (int t=0;t<4;t+=B) begin
            symbols={D{SKP}};
            if (!t) for (int l=0;l<N;l++) symbols[W*l+:8]=COM;
            status[3*LANE+:3]=fault && t==0 ? 7 : 0;
            @(negedge clk);
        end
        symbols=0; keys=0; status=0;
    endtask
    task automatic send(input logic [255:0] bytes, input logic [31:0] k, input int fault=-1);
        step='1;
        for (int i=0;i<(fault==24 || k==K && PADDED ? 24+D : 24);i+=D) begin
            for (int l=0;l<N;l++) for (int b=0;b<B;b++) begin
                symbols[W*l+8*b+:8]=bytes[8*(i+N*b+l)+:8];
                keys[B*l+b]=k[i+N*b+l];
            end
            status[3*LANE+:3]=i!=fault ? 0 : DECODE ? 4 : 7;
            if (DECODE && i==fault) begin
                int b;
                b=PADDED ? 4/N : 0;
                symbols[W*LANE+8*b+:8]=EDB; keys[B*LANE+b]=1;
            end
            @(negedge clk);
        end
        symbols=0; keys=0; status=0;
    endtask
    int acks, naks, errors, writes, duplicates, physical;
    bit [63:0] wire_dl;
    always @(posedge clk) if (rst_n) begin
        if (dl.bad_tlp || dl.bad_dllp) $fatal(1,"duplicate error report");
        if (|lane_error) begin
            if (lane_error!==(N'(1)<<LANE)) $fatal(1,"wrong physical lane");
            physical++;
        end
        if (stream_error || |dl.framing_lane)
            $fatal(1,"duplicate lane report or early flush");
        if (dl.duplicate) duplicates++;
        if (run) for (int i=0;i<D;i++) begin
            wire_dl={tx_data[8*i+:8],wire_dl[63:8]};
            if (tx_k[i] && tx_data[8*i+:8]==END_K && wire_dl[15:14]==0) begin
                if (wire_dl==={END_K,dllp_crc(ack_packet(1,12'hfff)),ack_packet(1,12'hfff),SDP}) naks++;
                else if (wire_dl==={END_K,dllp_crc(0),32'd0,SDP}) acks++;
                else $fatal(1,"wrong response %h",wire_dl);
            end
        end
        if (rx_error || framing_error) begin errors++; run<=0; end
        if (|rx_tlp_valid) begin
            if (rx_tlp_valid!==1 || rx_tlp[T-1:0]!==T'(BODY) || dl.rx_dwords[10:0] !== (PADDED ? 5 : 4))
                $fatal(1,"wrong payload");
            writes++;
        end
    end
    initial begin
        if (24%D || LANE>=N || (PADDED && (D!=8 || (N==8 ? LANE<4 : !DECODE))) ||
            (SAME && !AFTER && !LANE) || (IN_SKP && (!AFTER || SAME || DECODE)))
            $fatal(1,"unsupported error position");
        repeat(3) @(negedge clk); rst_n=1; run=1; capture=1;
        step='1; status='1; @(negedge clk); // no RxValid
        aligned=1; step=0; @(negedge clk); // no transfer
        status=0; start();
        for (int i=0;i<2;i++) begin
            logic [1:0] phase;
            phase=i ? FC2 : FC1;
            send({fc(phase,2),fc(phase,1),fc(phase,0)},24'h818181);
            wait(i ? dl_active : dl_up); @(negedge clk);
        end
        repeat(10) @(negedge clk); skip(0);
        send(write0(),K,IN_SKP ? -1 : FAULT);
        if (IN_SKP) skip(1);
        repeat(SKEW+4) @(negedge clk);
        if (run || acks || naks || !dl_active) $fatal(1,"Recovery entry");
        capture=0; repeat(4) @(negedge clk);
        capture=1; start(); run=1; repeat(36) @(negedge clk);
        if (physical!=1 || errors!=1 || writes!=AFTER || acks!=AFTER || naks!=!AFTER)
            $fatal(1,"after=%b rx_error=%d writes=%d ACK=%d NAK=%d",AFTER,errors,writes,acks,naks);
        send(write0(),K);
        repeat(36) @(negedge clk);
        if (errors!=1 || writes!=1 || duplicates!=AFTER || acks!=1+int'(AFTER) || naks!=!AFTER)
            $fatal(1,"replay ACK=%d NAK=%d writes=%d duplicates=%d",acks,naks,writes,duplicates);
        skip(1); repeat(4) @(negedge clk);
        if (physical!=2 || errors!=2 || dl.ack_valid || naks!=!AFTER) $fatal(1,"SKP fault");
        $display("PASS x%0d Gen%0d W%0d skew=%0d lane=%0d after=%b decode=%b same=%b SKP=%b",
                 N,G,W,SKEW,LANE,AFTER,DECODE,SAME,IN_SKP);
        $finish;
    end
    initial #5000 $fatal(1,"timeout");
endmodule
