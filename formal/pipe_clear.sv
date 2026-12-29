// PIPE 5.1 Table 8-5. Exercise independent error-counter resets at
// address 000h while unrelated alignment writes contend at 008h.
module proof_pipe_clear (
    input logic clk, request_clear, align_blocks, rate_ready,
    input logic send_ack, send_report,
    input logic [6:0] sample_count,
    input logic [5:0] error_count
);
    logic rst_n=0, online=0;
    logic [7:0] p2m;
    wire [7:0] m2p;
    wire clear_done, margin_idle;
    pcie_pipe_bus dut(.*,.phy_status(1'b0),.gen(3'd5),.pclk_rate(5'd4),
        .margin_control(request_clear ? 12'h004 : 12'd0),
        .tx_eq_phase(1'b0),.eval_req(1'b0),.eval_reject(1'b0),.eval_phase(1'b0),
        .elastic_reset(1'b0),.polarity(1'b0),.deemph(18'd1),.peer_limits(12'd0),
        .tx_margin(3'd0),.presets_ready(),.preset_taps(),.local_limits(),
        .margin_status(),.samples(),.errors(),.eval_done(),.eval_good());

    // The PHY can send a periodic report before or after Write Ack.
    // Each group updates SampleCount then commits ErrorCount.
    logic [2:0] part;
    logic need_ack, return_ack;
    wire ack=part==0 && need_ack && send_ack;
    wire begin_report=part==0 && !ack && !return_ack && send_report;
    always_comb case (part)
        1: p2m=8'h01;
        2: p2m={1'b0,sample_count};
        3: p2m=8'h20;
        4: p2m=8'h02;
        5: p2m={2'b0,error_count};
        default: p2m=ack ? 8'h50 : begin_report ? 8'h10 : 0;
    endcase

    // Each outgoing write has three bytes. Predict the next transaction
    // using only external requests and the in-flight bus obligations.
    logic [1:0] byte_no;
    logic align, to_clear, outstanding, acknowledged, done;
    wire free_bus=online && byte_no==0 && !return_ack && !need_ack && rate_ready;
    wire align_write=free_bus && align!=align_blocks;
    wire clear_write=free_bus && !align_write && request_clear && !outstanding && !done;
    wire finish=part==5 && error_count==0 && acknowledged;
    logic early_zero, cancelled;
    always_ff @(posedge clk) begin
        rst_n<=1;
        online<=rst_n;
        if (!rst_n) begin
            part<=0; need_ack<=0; return_ack<=0;
            byte_no<=0; align<=0; to_clear<=0;
            outstanding<=0; acknowledged<=0; done<=0;
            early_zero<=0; cancelled<=0;
        end else begin
            if (part==5) part<=0;
            else if (begin_report || part!=0) part<=part+1'b1;
            if (part==5) return_ack<=1;
            else if (byte_no==0) return_ack<=0;
            if (byte_no==3) need_ack<=1;
            else if (ack) need_ack<=0;
            if (align_write || clear_write) begin
                byte_no<=1;
                to_clear<=clear_write;
                align<=align_blocks;
            end else if (byte_no!=0) byte_no<=byte_no+1'b1;
            if (clear_write) begin
                outstanding<=1; early_zero<=0; cancelled<=0;
            end else if (finish) outstanding<=0;
            if (ack && to_clear) acknowledged<=1;
            else if (finish) acknowledged<=0;
            if (outstanding && !request_clear) cancelled<=1;
            if (outstanding && !acknowledged && part==5 && !error_count) early_zero<=1;
            done<=finish;
        end
    end

    always_comb if (rst_n) begin
        case (byte_no)
            0: assert(m2p==(return_ack ? 8'h50 : 0));
            1: assert(m2p==8'h20);
            2: assert(m2p==(to_clear ? 0 : 8'h08));
            3: assert(m2p==(to_clear ? 8'h04 : 8'(align)));
        endcase
        assert(clear_done==done);
        assert(margin_idle==!outstanding);
        cover(done && early_zero);
        cover(done && cancelled && !request_clear);
        cover(align_write && request_clear && !outstanding && !done);
        cover(acknowledged && align_write);
    end
    // Relate each byte position to the serializer and parser for induction.
    // The checks use no internal state to drive the reference endpoint.
    always_comb if (rst_n) begin
        assert(dut.bus_ready==online && dut.tx_state==byte_no);
        assert(dut.ack_pending==return_ack && dut.waiting==need_ack);
        assert(dut.posted==(acknowledged ? 3 : outstanding ? 5 : 0));
        assert(!acknowledged || outstanding);
        assert((outstanding && !acknowledged)==(to_clear && (byte_no!=0 || need_ack)));
        assert(!need_ack || byte_no==0);
        assert(dut.prev_align==align && !dut.reset_pending && !dut.read_pending);
        assert(!dut.prev_eval && !dut.invalid && !dut.prev_margin && !dut.prev_polarity);
        assert(dut.prev_deemph==1 && !dut.prev_limits && !dut.prev_tx_margin);
        if (byte_no!=0) begin
            assert(dut.left==1 && dut.addr==(to_clear ? 0 : 8));
            assert(dut.payload[7:0]==(to_clear ? 4 : 8'(align)));
        end
        assert(part<=5 && dut.rx_state==(part>=3 ? part-3 : part));
        if (part!=0 && part!=3) assert(!dut.page && dut.opcode==(part<3 ? 1 : 2));
        if (part==2 || part==5) assert(dut.idx==(part==2 ? 1 : 2));
    end
endmodule
