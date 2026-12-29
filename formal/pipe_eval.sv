// PIPE 5.1 sections 7.1.7, 7.2.11 and 8.28. Decode the actual M2P
// stream. A polarity write competes with evaluation for the same bus.
module proof_pipe_eval (
    input logic clk, eval_req, eval_reject, eval_phase, polarity,
    input logic send_ack, send_score, input logic [7:0] score
);
    logic rst_n=0;
    wire [7:0] m2p;
    logic [7:0] p2m;
    wire eval_done, eval_good;
    pcie_pipe_bus #(.MIN_FOM(80)) dut(.*,.phy_status(1'b0),.gen(3'd5),.pclk_rate(5'd4),
        .tx_eq_phase(1'b0),
        .rate_ready(1'b1),.align_blocks(1'b0),.elastic_reset(1'b0),
        .tx_margin(3'd0),.margin_control(12'd0),.deemph(18'd1),.peer_limits(12'd0),
        .presets_ready(),.preset_taps(),.local_limits(),.margin_status(),.samples(),
        .errors(),.clear_done(),.margin_idle());

    // With these inputs all MAC writes are three-byte committed writes.
    logic [15:0] prefix;
    wire write=prefix[15:8]==8'h20;
    wire control=prefix==16'h2006;
    wire launch=control && m2p[0];
    logic owe_ack, owe_score;
    logic [1:0] reply;
    wire ack=reply==0 && owe_ack && send_ack;
    wire result=reply==2;
    always_comb case (reply)
        1: p2m=8'h0a;
        2: p2m=score;
        default: p2m=ack ? 8'h50 : owe_score && send_score ? 8'h20 : 0;
    endcase
    always_ff @(posedge clk) begin
        rst_n<=1;
        if (!rst_n) begin
            prefix<=0; owe_ack<=0; owe_score<=0; reply<=0;
        end else begin
            prefix<={prefix[7:0],m2p};
            if (write) owe_ack<=1;
            else if (ack) owe_ack<=0;
            if (launch) owe_score<=1;
            else if (result) owe_score<=0;
            if (reply==0) reply<=p2m==8'h20 ? 1 : 0;
            else reply<=result ? 0 : 2;
        end
    end

    // Compare the data byte with the request sampled immediately before
    // its command byte. A cancellation during serialization still retires
    // the score, but cannot retract a write that has already started.
    logic [2:0] phases, requests;
    logic [2:0] last;
    logic [5:0] older;
    logic ended, stale, expect_done, good;
    logic [3:0] withdrawn;
    wire valid=eval_phase && eval_req && !eval_reject;
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            phases<=0; requests<=0; last<=0; older<=0; ended<=0; stale<=0;
            expect_done<=0; good<=0; withdrawn<=0;
        end else begin
            phases<={phases[1:0],eval_phase};
            requests<={requests[1:0],valid};
            if (control) begin
                older<={older[2:0],last};
                last<=m2p[2:0];
                ended<=0;
            end else if (last[1] && !phases[2]) ended<=1;
            if (launch) stale<=!(&requests[1:0] && valid);
            else if (!valid) stale<=1;
            expect_done<=result && !stale && valid;
            good<=score>=80;
            withdrawn<={withdrawn[2:0],ack && requests[0] && eval_phase && !eval_req && !last[1]};
        end
    end

    // Bridge the observed bytes to in-flight writes for induction.
    // These are assertions, not constraints on DUT behavior.
    wire busy=dut.tx_state!=0;
    wire sending=busy && dut.addr==6;
    wire starting=sending && dut.payload[0];
    always_comb if (rst_n) begin
        assert(dut.prev_deemph==1 && !dut.prev_limits && !dut.prev_tx_margin);
        assert(!dut.prev_margin && !dut.count_reset && !dut.prev_align && !dut.reset_pending);
        assert(dut.rx_state==reply && !dut.read_pending && !dut.dirty);
        if (reply!=0) assert(owe_score && dut.opcode==2 && dut.page==0);
        if (reply==2) assert(dut.idx==10);
        assert(dut.waiting==owe_ack && !(busy && owe_ack));
        if (busy || owe_ack) assert(dut.addr==3 || dut.addr==6);
        if (busy) assert(dut.tx_state<=3 && dut.left==1);
        assert(dut.posted==(owe_score || starting ? 1 : 0));
        if (owe_score) begin
            assert(!starting);
            assert(!stale==(dut.prev_eval[0] && !dut.clear_phase && !dut.clear_eval && !dut.invalid));
        end
        assert(!ended || last[1]);
        assert(!dut.prev_eval[0] || dut.prev_eval==3);
        assert(!dut.prev_eval[2] || dut.invalid);
        if (sending) assert(dut.prev_eval==dut.payload[2:0]);
        else begin
            assert(last==dut.prev_eval);
            assert(dut.clear_phase==(last[1] && (ended || !(&phases))));
        end
    end
    always_comb if (rst_n) begin
        if (write) assert(!owe_ack);
        if (control) begin
            if (m2p[0]) assert(m2p[1] && !last[0] && requests[2] && !owe_score);
            // InvalidRequest follows a separate low Eval write. It can
            // fall only with the next committed evaluation (Figure 8-14).
            if (m2p[2]) assert(!last[0] && !m2p[0]);
            if (last[2] && !m2p[2]) assert(m2p[0]);
            if (!last[1] && m2p[1]) assert(m2p[0]);
            if (ended || !phases[2]) assert(!m2p[1]);
            else if (last[1]) assert(m2p[1]);
        end
        assert(eval_done==expect_done);
        if (eval_done) assert(eval_good==good);
        cover(withdrawn[3] && !control && !last[1] && (&phases) && !(|requests));
        cover(control && ended && requests[2] && !m2p[1]);
        cover(result && stale && valid && !last[0]);
        cover(eval_done && eval_good);
        cover(control && {older,last,m2p[2:0]}==12'o3263);
    end
endmodule
