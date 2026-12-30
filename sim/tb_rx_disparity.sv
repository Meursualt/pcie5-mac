// Inject a PIPE or ordered-set error. Only BAD_OS=4 delays the
// affected lane so its peer ends the data stream first.
module tb_rx_disparity #(parameter int N=1, G=1, W=8, SKEW=0, LANE=0,
                         parameter bit AFTER=0, DECODE=0, SAME=0, IN_SKP=0,
                         parameter int BAD_OS=0, PHASE=0, ROW=0, CODE_AT=-1,
                         parameter bit CLOSE=0);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    localparam int T=1184, B=W/8, D=N*B;
    localparam bit PADDED=AFTER && SAME, KEEP=AFTER || BAD_OS==1;
    localparam bit CODE_FAULT=CODE_AT>=0;
    localparam bit RESUMED=BAD_OS==3 || BAD_OS==5 || BAD_OS==6;
    localparam int FAULT=SAME ? (AFTER ? 24 : 0) : (AFTER ? 24 : D);
    bit clk, rst_n, capture, run, aligned, measuring;
    bit [N-1:0] seen_ts1;
    bit cut, replaying;
    // On a narrow link an Ack can already be on the wire when the
    // parser detects the bad set. Finish it before pausing for training.
    wire draining=measuring && !run;
    wire passing=run || draining;
    always #5 clk=!clk;
    bit [N-1:0] step;
    bit [D-1:0] keys;
    bit [W*N-1:0] symbols;
    bit [3*N-1:0] status;
    wire [W*N-1:0] data, tx_data;
    wire [D-1:0] data_k, tx_k;
    wire [N-1:0] lane_error;
    wire legacy_tail_pending;
    wire valid, block_start, os_boundary, rx_error, stream_error, framing_error, dl_up, dl_active;
    wire [2:0] rx_tlp_valid;
    wire [3*T-1:0] rx_tlp;
    wire [W*N-1:0] delayed;
    wire [D-1:0] delayed_k;
    wire [N-1:0] delayed_step;
    for (genvar l=0;l<N;l++) begin : skew
        localparam int DELAY=(BAD_OS==4 ? l==LANE : l!=LANE) ? SKEW : 0;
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
        .clk,.rst_n,.state(run ? pcie_pkg::L0 : draining ? pcie_pkg::RC_EXIT : pcie_pkg::RC_LOCK),.gen(3'(G)),
        .disable_scramble(1'b1),.precode(1'b0),.check_pattern(1'b0),.seed_index((3*N)'(0)),
        .rx_valid({N{aligned}}),.rx_data_valid(delayed_step),.rx_start_block(N'(0)),.rx_header((2*N)'(0)),
        .rx_status(status),.rx_data(delayed),.rx_k(delayed_k),
        .active({N{1'b1}}),.link_width(5'(N)),.lane_base(4'd0),.reversed(1'b0),
        .clear_runs(1'b0),.capture_data(capture),.legacy_tail_pending,.framing_error,.lane_error,
        .stream_data(data),.stream_k(data_k),.stream_valid(valid),.block_start,.os_boundary,.rx_error,.stream_error);
    pcie_dl #(.LANES(N),.PIPE_WIDTH(W)) dl(
        .clk,.rst_n,.link_up(rst_n),.in_l0(run),.tx_hold(1'b0),.capture_data(capture),
        .gen(3'(G)),.mps(3'd0),.link_width(5'(N)),.pclk_rate(5'(G+1-$clog2(B))),.tx_data,.tx_k,
        .symbol_step(rst_n),.tx_take(passing),.pause_req(draining),.block_offset(4'd0),
        .rx_valid(valid),.block_start,.os_boundary,.rx_error(stream_error),.rx_data(data),.rx_k(data_k),
        .link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),.dl_up,.dl_active,
        .tx_valid(3'd0),.tx_tlp((3*T)'(0)),.tx_dwords(33'd0),.posted_cfg(1'b0),.io_cfg(42'd0),
        .rx_tlp_valid,.rx_tlp,.rx_ready(3'b111),.aspm_reject(1'b0),.pm_valid(1'b0),
        .block_tlp(1'b0),.ack_only(1'b0),.pm_type(8'd0),.framing_error);

    localparam logic [159:0] BODY=PADDED ? 160'hcafe4512_12345678_00100000_ff001000_02000040 :
                                           160'h12345678_00100000_0f001000_01000040;
    localparam logic [159:0] NEXT_BODY=160'h89abcdef_04100000_0f001000_01000040;
    localparam logic [31:0] K=PADDED ? (N==8 ? 32'hf8000001 : 32'h08000001) : 32'h00800001;
    function automatic logic [63:0] fc(input logic [1:0] phase, cls);
        logic [31:0] p;
        p=fc_packet(phase,cls,cls==2 ? 0 : 8,cls==2 ? 0 : cls==0 ? 64 : 8,0,0);
        return {END_K,dllp_crc(p),p,SDP};
    endfunction
    function automatic logic [255:0] write_packet(input bit second);
        logic [31:0] c;
        logic [159:0] body;
        body=second ? NEXT_BODY : BODY;
        c=seq_crc(12'(second));
        for (int i=0;i<(PADDED ? 20 : 16);i++) c=crc_byte(c,body[8*i+:8]);
        if (PADDED) return {N==8 ? {4{PAD}} : 32'd0,END_K,~c,BODY,16'b0,STP};
        return {64'b0,END_K,~c,body[127:0],7'd0,second,8'd0,STP};
    endfunction
    task automatic train(input bit ts1);
        for (int t=0;t<16/B;t++) begin
            for (int l=0;l<N;l++) for (int b=0;b<B;b++) begin
                int j;
                j=t*B+b;
                step[l]=1; keys[B*l+b]=j==0;
                symbols[W*l+8*b+:8]=j==0 ? COM : j==1 ? 1 : j==2 ? l : j==3 ? 32 :
                                j==4 ? 6 : j>=6 ? (ts1 ? TS1_ID : TS2_ID) : 0;
            end
            @(negedge clk);
            if (ts1 && &seen_ts1 && !legacy_tail_pending) capture=0;
        end
        symbols=0; keys=0;
    endtask
    // Retimers change the preceding SKP by -1, 0, 1 or 2 symbols.
    // BAD_OS=1..4 replace the first SKP after COM with another COM
    // without a PHY error indication. BAD_OS=2 cuts
    // off the last word. BAD_OS=3 resumes the same packet immediately
    // after the broken set, without changing its LCRC or END.
    // BAD_OS=4 leaves ROW symbols of an incomplete word on both
    // lanes. The good lane ends the stream first with TS1. AFTER
    // selects a complete write whose END is in the last partial word.
    // BAD_OS=5 sees SKP, a failed EIOS candidate, and another SKP in
    // one word. BAD_OS=6 interrupts an unfinished set with a lone COM
    // carrying a PHY removal indication.
    // CODE_AT=0 reports disparity on a removed SKP. A positive
    // offset replaces that TS2 symbol with EDB and reports decode
    // failure. CLOSE substitutes EIOS for SKP, so neither lane can
    // finish the last deskew word with later data.
    task automatic bad_set;
        // Position the ordered set on PIPE independently of the
        // remaining data in the deskew word.
        localparam int SHIFT=(PHASE-ROW+B)%B, EDIT=SHIFT==3 ? -1 : SHIFT;
        // ROW=0 leaves eight bytes including the whole LCRC. Other
        // rows finish the partial deskew word with the original tail.
        localparam int RESUME=RESUMED ? (ROW==0 ? 8/N : B-ROW) : 0;
        localparam int AT=1280+EDIT+ROW, FIRST=AT-24/N+(BAD_OS==2 ? B : BAD_OS==4 && !AFTER ? B-ROW : RESUME);
        localparam int BAD=AT+(BAD_OS==5 ? 2 : 0);
        localparam int TAIL=BAD+(CODE_AT>0 ? 16 : BAD_OS==6 ? 5 : 4), STOP=TAIL+RESUME;
        localparam int CODE_WORD=(AT+CODE_AT)/B*B;
        logic [255:0] packet;
        packet=write_packet(0);
        for (int t=0;t<STOP;t+=B) begin
            symbols=0; keys=0;
            status[3*LANE+:3]=CODE_FAULT && t==CODE_WORD ? (CODE_AT ? 4 : 7) :
                              BAD_OS==6 && t==AT+4 ? 2 : 0;
            for (int l=0;l<N;l++) for (int b=0;b<B;b++) begin
                int j, p;
                j=t+b;
                if (j<4+EDIT || (j>=AT && j<TAIL)) begin
                    if (CLOSE && j>=AT) begin
                        keys[B*l+b]=1;
                        symbols[W*l+8*b+:8]=j==AT ? COM : IDL;
                    end else if (CODE_AT>0 && j>=AT) begin
                        if (l==LANE && j==AT+CODE_AT) begin
                            keys[B*l+b]=1;
                            symbols[W*l+8*b+:8]=EDB;
                        end else begin
                            keys[B*l+b]=j==AT;
                            symbols[W*l+8*b+:8]=j==AT ? COM : j==AT+1 ? 1 : j==AT+2 ? l :
                                j==AT+3 ? 32 : j==AT+4 ? 6 : j>=AT+6 ? TS2_ID : 0;
                        end
                    end else if (BAD_OS==6 && l==LANE && j>=AT) begin
                        keys[B*l+b]=j==AT || j==AT+4;
                        symbols[W*l+8*b+:8]=keys[B*l+b] ? COM : 0;
                    end else begin
                        keys[B*l+b]=1;
                        symbols[W*l+8*b+:8]=(j==0 || j==AT || j==BAD ||
                                           (!CODE_FAULT && j==BAD+1 && l==LANE)) ? COM : SKP;
                    end
                end else if (j>=FIRST && j<STOP) begin
                    p=(j-FIRST-(j>=TAIL ? TAIL-AT : 0))*N+l;
                    keys[B*l+b]=K[p];
                    symbols[W*l+8*b+:8]=packet[8*p+:8];
                end
            end
            @(negedge clk);
        end
        symbols=0; keys=0; status=0;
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
    int acks, naks, errors, writes, duplicates, physical, cuts;
    int cycle, end_at, bad_at, pin_end, removed_at;
    wire [31:0] ack=ack_packet(0,12'(BAD_OS && acks==1+int'(KEEP)));
    bit [63:0] wire_dl;
    always @(posedge clk) if (rst_n) begin
        if (dl.bad_tlp || dl.bad_dllp) $fatal(1,"duplicate error report");
        if (|lane_error) begin
            if (lane_error!==(N'(1)<<LANE)) $fatal(1,"wrong physical lane");
            physical++;
        end
        if (measuring || (BAD_OS==4 && !replaying && !run)) begin
            cycle++;
            if (status[3*LANE+:3]==2) removed_at=cycle;
            if (CODE_FAULT && status[3*LANE+2]) begin
                if (lane_error[LANE]!==1) $fatal(1,"missing PIPE error on the fault beat");
                if (CODE_AT ? rx.keep[LANE*B+(PHASE+CODE_AT)%B]!==0 : rx.keep[LANE*B+:B]!==0)
                    $fatal(1,"expected removed fault");
                bad_at=cycle;
            end
            // The interrupted tail must reach PIPE even if the receiver
            // discards it before the aligned data interface.
            if (RESUMED && delayed_step[N-1]) for (int j=D-B;j<D;j++)
                if (delayed_k[j] && delayed[8*j+:8]==END_K) pin_end=cycle;
            for (int j=N-1;j<D;j+=N)
                if (valid && data_k[j] && data[8*j+:8]==END_K) end_at=cycle;
            if (!CODE_FAULT && rx.os_valid[LANE] &&
                (rx.os_kind[4*LANE+:4]==OS_BAD || rx.os_tail[4*LANE+:4]==OS_BAD)) begin
                if (BAD_OS==5 && (rx.os_kind[4*LANE+:4]!=OS_SKP || rx.os_tail[4*LANE+:4]!=OS_BAD))
                    $fatal(1,"lost SKP or failed EIOS candidate");
                bad_at=cycle;
            end
        end
        if (BAD_OS==4 && bad_at && !replaying) begin
            if (valid && !run && !measuring) begin
                if (!capture || !legacy_tail_pending || cut || seen_ts1!==~(N'(SKEW!=0)<<LANE))
                    $fatal(1,"misplaced partial word");
                for (int j=ROW*N;j<D;j++)
                    if ({data_k[j],data[8*j+:8]}!=={1'b1,RX_ERROR_K})
                        $fatal(1,"bad suffix on a closed lane");
                cut=1;
            end
            for (int i=0;i<N;i++)
                if (rx.os_valid[i] && rx.os_kind[4*i+:4]==OS_TS1) seen_ts1[i]=1;
        end
        if (|dl.framing_lane) $fatal(1,"duplicate lane report");
        if (!BAD_OS && stream_error) begin
            if (rx_error || !physical || (!IN_SKP && physical==1))
                $fatal(1,"stream cut before fault retirement");
            cuts++;
        end
        if (dl.duplicate) duplicates++;
        if (passing) for (int i=0;i<D;i++) begin
            wire_dl={tx_data[8*i+:8],wire_dl[63:8]};
            if (tx_k[i] && tx_data[8*i+:8]==END_K && wire_dl[15:14]==0) begin
                if (wire_dl==={END_K,dllp_crc(ack_packet(1,12'hfff)),ack_packet(1,12'hfff),SDP}) naks++;
                else if (wire_dl==={END_K,dllp_crc(ack),ack,SDP}) acks++;
                else $fatal(1,"wrong response %h",wire_dl);
            end
        end
        if (rx_error || framing_error) begin errors++; run<=0; end
        if (|rx_tlp_valid) begin
            if (rx_tlp_valid!==1 || rx_tlp[T-1:0]!==T'(BAD_OS && writes==1 ? NEXT_BODY : BODY) ||
                dl.rx_dwords[10:0] !== (PADDED ? 5 : 4))
                $fatal(1,"wrong payload");
            writes++;
        end
    end
    initial begin
        if (24%D || LANE>=N || (BAD_OS && (BAD_OS>6 || PHASE<0 || PHASE>=B || ROW<0 || ROW>=B || (AFTER && BAD_OS!=4) || SAME || DECODE || IN_SKP)) ||
            (CLOSE && (CODE_AT!=0 || BAD_OS>2)) ||
            (CODE_FAULT && (!BAD_OS || BAD_OS>3 || CODE_AT>15 || (!CODE_AT && PHASE))) ||
            (BAD_OS==4 && (N!=2 || PHASE || !ROW)) ||
            (BAD_OS==5 && (W!=32 || PHASE!=3)) || (BAD_OS==6 && PHASE) ||
            (PADDED && (D!=8 || (N==8 ? LANE<4 : !DECODE))) ||
            (SAME && !AFTER && !LANE) || (IN_SKP && (!AFTER || SAME || DECODE)))
            $fatal(1,"unsupported error position");
        repeat(3) @(negedge clk); rst_n=1; run=1; capture=1;
        step='1; status='1; @(negedge clk); // no RxValid
        aligned=1; step=0; @(negedge clk); // no transfer
        status=0; train(0);
        for (int i=0;i<2;i++) begin
            logic [1:0] phase;
            phase=i ? FC2 : FC1;
            send({fc(phase,2),fc(phase,1),fc(phase,0)},24'h818181);
            wait(i ? dl_active : dl_up); @(negedge clk);
        end
        repeat(10) @(negedge clk);
        if (BAD_OS) begin
            measuring=1;
            bad_set();
            if (BAD_OS==4) begin
                // Local retrain. Keep capture through RC_EXIT and into
                // RC_LOCK until each lane has actually decoded TS1.
                run=0; train(1);
                measuring=0; train(1);
                if (!cut || capture) $fatal(1,"missing final partial word");
            end else repeat((8+D-1)/D) @(negedge clk);
        end else begin
            skip(0);
            send(write_packet(0),K,IN_SKP ? -1 : FAULT);
            if (IN_SKP) skip(1);
        end
        repeat(SKEW+4) @(negedge clk);
        measuring=0;
        if (RESUMED && !pin_end) $fatal(1,"missing PIPE END after broken SKP");
        if (BAD_OS==6 && (!removed_at || bad_at!=removed_at+1))
            $fatal(1,"missing failed candidate at shortened COM");
        if (!CODE_FAULT && BAD_OS==3 && W==32 && PHASE>=2 && ROW==PHASE && LANE==N-1 &&
            bad_at!=pin_end+1) $fatal(1,"expected END in the fault detection word");
        if (run || (!BAD_OS && acks) || (BAD_OS<2 && naks) || !dl_active) $fatal(1,"Recovery entry");
        capture=0; if (CLOSE) aligned=0; repeat(4) @(negedge clk);
        aligned=1; capture=1; train(0); run=1; repeat(36) @(negedge clk);
        if (physical!=1 || errors!=1 || writes!=KEEP || acks!=KEEP || naks!=!KEEP)
            $fatal(1,"keep=%b PIPE END=%d END=%d OS_BAD=%d errors=%d writes=%d ACK=%d NAK=%d",
                   KEEP,pin_end,end_at,bad_at,errors,writes,acks,naks);
        replaying=1;
        send(write_packet(0),K);
        repeat(36) @(negedge clk);
        if (errors!=1 || writes!=1 || duplicates!=KEEP || acks!=1+int'(KEEP) || naks!=!KEEP)
            $fatal(1,"replay ACK=%d NAK=%d writes=%d duplicates=%d",acks,naks,writes,duplicates);
        if (BAD_OS) begin
            send(write_packet(1),K);
            repeat(36) @(negedge clk);
            if ((!RESUMED && (end_at!=0)!=KEEP) || !bad_at || physical!=1 || errors!=1 || writes!=2 ||
                duplicates!=KEEP || acks!=2+int'(KEEP) || naks!=!KEEP || !dl_active)
                $fatal(1,"bad SKP: END=%d OS_BAD=%d writes=%d ACK=%d NAK=%d",end_at,bad_at,writes,acks,naks);
            if (CODE_FAULT)
                $display("PASS Gen%0d x%0d W%0d lane=%0d code=%0d case=%0d phase=%0d row=%0d ACK=%0d NAK=%0d",
                   G,N,W,LANE,CODE_AT,BAD_OS,PHASE,ROW,acks,naks);
            else if (BAD_OS==4)
                $display("PASS Gen%0d x2 W%0d lane=%0d row=%0d TS1 cut, writes=%0d ACK=%0d NAK=%0d",G,W,LANE,ROW,writes,acks,naks);
            else if (RESUMED)
                $display("PASS Gen%0d x%0d W%0d skew=%0d phase=%0d row=%0d case=%0d spliced write, PIPE END=%0d OS_BAD=%0d, NAK fff, ACK 0/1",
                         G,N,W,SKEW,PHASE,ROW,BAD_OS,pin_end,bad_at);
            else if (KEEP)
                $display("PASS Gen%0d x%0d W%0d skew=%0d phase=%0d row=%0d OS_BAD minus END=%0d PCLK, ACK 0/0/1",
                         G,N,W,SKEW,PHASE,ROW,bad_at-end_at);
            else $display("PASS Gen%0d x%0d W%0d skew=%0d phase=%0d row=%0d interrupted write, NAK fff, ACK 0/1",
                          G,N,W,SKEW,PHASE,ROW);
            $finish;
        end
        skip(1); repeat(4) @(negedge clk);
        if (physical!=2 || errors!=2 || cuts!=1+int'(IN_SKP) || dl.ack_valid || naks!=!AFTER) $fatal(1,"SKP fault");
        $display("PASS x%0d Gen%0d W%0d skew=%0d lane=%0d after=%b decode=%b same=%b SKP=%b",
                 N,G,W,SKEW,LANE,AFTER,DECODE,SAME,IN_SKP);
        $finish;
    end
    initial #(BAD_OS ? 20000 : 5000) $fatal(1,"timeout");
endmodule
