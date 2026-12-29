// PIPE 5.1 §§6.1.4, 8.28, 9.9. One static-table lane, 32-bit Original PIPE.
// Inputs select legal clocks independently on either side of a handover.
// The PHY may delay Write_ACK forever. It can also initiate a read or
// committed status write, one transaction at a time, during the wait.
module proof_fir_commit (
    input logic clk, rst_n, rate_ready, tx_eq_phase, align_blocks, polarity,
    input logic [2:0] gen,
    input logic [4:0] pclk_rate,
    input logic [17:0] deemph,
    input logic [11:0] peer_limits,
    input logic [1:0] peer
);
    wire [7:0] m2p, p2m;
    wire presets_ready;
    pcie_pipe_bus dut(.*,.phy_status(1'b0),.elastic_reset(1'b0),
        .eval_phase(1'b0),.eval_req(1'b0),.eval_reject(1'b0),
        .tx_margin(3'd0),.margin_control(12'd0),.eval_good(),.eval_done(),
        .clear_done(),.margin_idle(),.margin_status(),.samples(),.errors(),
        .local_limits(),.preset_taps());

    logic started=0, running, last_ready;
    logic [4:0] last_clock;
    logic [2:0] last_gen;
    always_ff @(posedge clk) begin
        started<=1;
        running<=rst_n;
        last_ready<=rst_n && rate_ready;
        last_clock<=pclk_rate;
        last_gen<=gen;
    end
    always_comb begin
        if (!started) assume(!rst_n);
        // Rate can already denote the new generation before the clock
        // handover. timer_pclk continues to report the old PCLK until then.
        assume(gen>=1 && gen<=5 && pclk_rate<=4);
        if (rate_ready) case (gen)
            1: assume(pclk_rate==0 || pclk_rate==2);
            2: assume(pclk_rate==1 || pclk_rate==2);
            3: assume(pclk_rate==2 || pclk_rate==3);
            4: assume(pclk_rate==3);
            5: assume(pclk_rate==4);
            default: ;
        endcase
        // Use arbitrary high-rate tap values distinct from Gen1/2.
        if (gen==1) assume(deemph==1);
        assume((gen>=3)==(deemph>1));
        if (tx_eq_phase) assume(gen>=3);
        if (started && last_ready && rate_ready)
            assume(pclk_rate==last_clock && gen==last_gen);
    end

    // Parse M2P bytes, independently of the write dispatcher. The
    // response data byte and the two write operands are never commands.
    logic [1:0] remaining;
    logic [7:0] cmd, addr;
    logic waiting, fir_wait, ack_due, read_due;
    logic [1:0] incoming;
    wire header=remaining==0;
    wire write_cmd=header && (m2p[7:4]==1 || m2p[7:4]==2);
    wire reply=header && m2p==8'h40;
    wire ack=header && m2p==8'h50;
    wire read_data=remaining==1 && cmd==8'h40;
    wire complete=remaining==1 && cmd[7:4]==2;
    wire commit=complete && cmd==8'h24 && addr==4;
    wire accept=running && incoming==0 && !read_due && !ack_due && !read_data;
    wire wr_ack=waiting && incoming==0 && peer==1;
    assign p2m=incoming==1 ? 8'h0a : incoming==2 ? 8'h80 : incoming==3 ? 8'h00 :
               wr_ack ? 8'h50 : accept && peer==2 ? 8'h20 : accept && peer==3 ? 8'h30 : 0;
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            remaining<=0; waiting<=0; fir_wait<=0;
            incoming<=0; ack_due<=0; read_due<=0;
        end else begin
            if (header) begin
                cmd<=m2p;
                remaining<=write_cmd ? 2 : reply ? 1 : 0;
            end else begin
                remaining<=remaining-1'b1;
                if (remaining==2) addr<=m2p;
            end
            if (complete || wr_ack) begin waiting<=complete; fir_wait<=commit; end
            incoming<=incoming==1 ? 2 : p2m==8'h20 ? 1 : p2m==8'h30 ? 3 : 0;
            ack_due<=incoming==2 || (ack_due && !ack);
            read_due<=incoming==3 || (read_due && !reply);
        end
    end

    // Last three wire values. Only a committed 404h changes the reference.
    logic [17:0] applied, last_target;
    logic [11:0] pair;
    always_ff @(posedge clk) begin
        last_target<=deemph;
        if (!rst_n) applied<=1;
        else begin
            if (remaining==1 && cmd==8'h14 && addr==2) pair[5:0]<=m2p[5:0];
            if (remaining==1 && cmd==8'h14 && addr==3) pair[11:6]<=m2p[5:0];
            if (commit) applied<={m2p[5:0],pair};
        end
    end

    // Independent elapsed time in nominal 250 ps units, including the
    // design's guard band. A phase exit with ACK pending restarts the wait.
    logic [10:0] elapsed;
    wire [10:0] quantum=11'd64>>pclk_rate;
    wire [10:0] minimum=applied>1 ? 1088 : 576; // 272 ns or 144 ns
    always_ff @(posedge clk) begin
        if (!rst_n || commit || (fir_wait && !tx_eq_phase)) elapsed<=0;
        else if (rate_ready && elapsed<1088) elapsed<=elapsed+quantum;
    end

    // Induction support ties the wire parser to the in-flight command.
    wire idle=dut.tx_state==0;
    wire sending=dut.tx_state>=1 && dut.tx_state<=3;
    wire fir=sending && dut.addr>=12'h402 && dut.addr<=12'h404;
    wire [17:0] target=dut.prev_deemph;
    wire [3:0] left=sending ? 4'(3*dut.left+1-dut.tx_state) : 0;
    logic [3:0] delay_count;
    always_ff @(posedge clk)
        delay_count<=rst_n && (ack_due || read_due) && !idle ? delay_count+1'b1 : 0;
    logic ack_on_reply, before_rate, handover;
    always_ff @(posedge clk) begin
        ack_on_reply<=rst_n && rate_ready && fir_wait && wr_ack && tx_eq_phase && presets_ready;
        before_rate<=rst_n && last_ready && !rate_ready && last_gen==gen && last_clock==pclk_rate;
        if (!rst_n || gen!=3) handover<=0;
        else if (before_rate && !rate_ready && last_gen==2 && last_clock==1 && pclk_rate==1)
            handover<=1;
    end
    always_comb if (started && rst_n) begin
        assert(dut.bus_ready==running && dut.tx_state<=4);
        assert(remaining==(dut.tx_state==2 ? 2 : dut.tx_state>=3 ? 1 : 0));
        assert(read_data==(dut.tx_state==4));
        assert(dut.waiting==waiting && fir_wait==(waiting && dut.addr==12'h404));
        assert(dut.ack_pending==ack_due && dut.read_pending==read_due);
        assert($onehot0({ack_due,read_due,read_data,incoming!=0}));
        assert(dut.rx_state==(incoming==0 ? 0 : incoming==2 ? 2 : 1));
        if (incoming!=0) assert(dut.opcode==(incoming==3 ? 3 : 2));
        if (!running) assert(idle && incoming==0 && !waiting && !ack_due && !read_due);
        if (idle) assert(m2p==(ack_due ? 8'h50 : read_due ? 8'h40 : 0));
        if (ack_due || read_due) assert(5'(delay_count)+left<=9);
        else assert(delay_count==0);
        if (sending) begin
            assert(!waiting && dut.left!=0);
            if (dut.tx_state==1) assert(write_cmd);
            else assert(cmd=={dut.left==1 ? 4'h2 : 4'h1,dut.addr[11:8]});
            if (dut.tx_state==3) assert(addr==dut.addr[7:0]);
            if (dut.left>1 && !fir) assert(dut.left==2 && (dut.addr==12'h406 || dut.addr<=1));
        end
        if (write_cmd) assert(!waiting);
        if (fir) begin
            assert(!presets_ready && dut.addr+dut.left==12'h405);
            case (dut.addr)
                12'h402: begin
                    if (write_cmd) assert(last_ready && target==last_target);
                    assert(dut.payload=={2'b0,target[17:12],2'b0,target[11:6],2'b0,target[5:0]});
                end
                12'h403: assert(pair[5:0]==target[5:0] &&
                               dut.payload=={10'd0,target[17:12],2'b0,target[11:6]});
                12'h404: assert(pair==target[11:0] && dut.payload=={18'd0,target[17:12]});
            endcase
        end else assert(applied==target);
        if (commit) assert({m2p[5:0],pair}==target);
        if (dut.stable) assert(elapsed>=minimum);
        else if (dut.settle!=0)
            assert(last_ready && last_clock<=4 && (17'(dut.settle)<<(6-last_clock))<=elapsed);
        if (presets_ready) begin
            assert(deemph==applied && (!fir_wait || tx_eq_phase));
            if (gen>=2) assert(elapsed>=minimum);
        end
        cover(commit && !rate_ready && target!=deemph);
        cover(ack && wr_ack && fir_wait);
        cover(reply && fir_wait && !rate_ready);
        // When ACK and phase exit are sampled together there is no
        // outstanding write in the next state, so readiness persists.
        if (ack_on_reply && rate_ready && !tx_eq_phase && deemph==last_target) begin
            assert(!fir_wait && presets_ready);
            cover(presets_ready);
        end
        cover(before_rate && last_gen==1 && last_clock==0 && !rate_ready && gen==5 && pclk_rate==0);
        cover(handover && rate_ready && gen==3 && pclk_rate==2 && !fir_wait && presets_ready);
        cover(fir_wait && !tx_eq_phase && elapsed>=1088 && wr_ack);
    end
endmodule
