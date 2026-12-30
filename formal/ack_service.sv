// Gen1 Table 3-7. Compete for consecutive eligible frame boundaries
// with a continuous TLP offer, any FC requests and in-order reception.
module proof_ack_service #(parameter int LANES=4, WIDTH=32,
    localparam int B=LANES*WIDTH/8, NT=(B+19)/20
) (input logic clk, rst_n, rx_valid, approaching, input logic [B-1:0] rx_k);
    pcie_dl #(.LANES(LANES),.PIPE_WIDTH(WIDTH),.MAX_PAYLOAD(4096),
              .RETRY_DEPTH(2),.RX_DEPTH(2),.CPL_DEPTH(2)) dut(
        .clk,.rst_n,.rx_valid,.rx_k,.link_up(1'b1),.in_l0(1'b1),.tx_hold(1'b0),.symbol_step(1'b1),
        .gen(3'd1),.mps(3'd5),.link_width(5'(LANES)),.rx_error(1'b0),
        .ack_only(1'b0),.pm_valid(1'b0));
    logic started=0;
    logic [3:0] blocked, credit_wait;
    logic [8:0] recent;
    logic after_ack;
    localparam int LIMIT=B==8 ? 10 : B==2 ? 7 : B==4 ? 6 : 5;
    wire finish=|dut.tv;
    wire data=dut.retry.grant;
    always_ff @(posedge clk) begin
        started<=1;
        recent<=rst_n ? {recent[7:0],B>=16 ? finish : approaching} : 0;
        after_ack<=rst_n && dut.ack_grant;
        if (!rst_n || data) blocked<=0;
        else blocked<=blocked+1'b1;
        if (!rst_n || !dut.fc_valid || dut.fc_grant) credit_wait<=0;
        else credit_wait<=credit_wait+1'b1;
    end
    always_comb begin
        assume(rst_n==started);
        assume(dut.dl_up && dut.dl_active && dut.pending_tlp && dut.ready && !dut.busy);
        assume(!dut.interrupted_tlp && dut.bad==0);
        for (int i=0;i<NT;i++) if (dut.tv[i])
            assume(dut.numbers[i*12+:12]==dut.seq_check.expected+12'($countones(dut.tv & NT'((1<<i)-1))));
        if (started) begin
            // On x1/x2 model a clean uninterrupted train. A 20-byte
            // minimum TLP needs ten, five or two and a half beats.
            if (B==2) assume(!approaching || recent==0);
            if (B==4) assume(!approaching || recent[3:0]==0);
            if (B==8) begin
                assume(!approaching || !recent[0]);
                assume($countones({recent[3:0],approaching})<=2);
            end
            if (LANES==1) begin
                assume(dut.near_end==(approaching || (WIDTH==16 && recent[0])));
                assume(dut.tail==recent[32/WIDTH-1]);
                assume(finish==recent[32/WIDTH]);
            end else if (LANES==2) begin
                assume(dut.tail==approaching);
                assume(finish==recent[0]);
            end
            if (LANES!=1) assume(!dut.near_end);
            assert(dut.accept==dut.tv && !dut.bad_tlp && !dut.duplicate);
            assert(dut.ack_grant==dut.ack_valid);
            if (B>=16 && after_ack) assert(!dut.ack_valid);
            if (B<16 && finish) assert(dut.ack_grant);
            if (B<16 && (finish || dut.tail || dut.near_end)) assert(!data);
            assert(blocked<=LIMIT && credit_wait<=12/(WIDTH/8)+1);
            cover(dut.ack_grant && dut.fc_valid && dut.replaying);
            cover(dut.fc_grant && dut.both_due);
            cover(data && dut.replaying && blocked>=(B==8 ? 10 : 3));
            if (B>=16) cover(dut.ack_grant && (&dut.tv) && (&recent[3:0]));
        end
    end
endmodule
