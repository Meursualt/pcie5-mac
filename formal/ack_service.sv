// Gen1 Table 3-7. Compete for consecutive eligible frame boundaries
// with a continuous TLP offer, any FC requests and clean in-order or duplicate TLPs.
module proof_ack_service #(parameter int LANES=4, WIDTH=32, PINS=LANES, MPS=5,
    localparam int B=LANES*WIDTH/8, NT=(PINS*WIDTH/8+19)/20
) (input logic clk, rst_n, rx_valid, approaching, input logic [PINS*WIDTH/8-1:0] rx_k);
    pcie_dl #(.LANES(PINS),.PIPE_WIDTH(WIDTH),.MAX_PAYLOAD(4096),
              .RETRY_DEPTH(2),.RX_DEPTH(2),.CPL_DEPTH(2)) dut(
        .clk,.rst_n,.rx_valid,.rx_k,.link_up(1'b1),.in_l0(1'b1),.tx_hold(1'b0),.symbol_step(1'b1),
        .gen(3'd1),.mps(3'(MPS)),.link_width(5'(LANES)),.rx_error(1'b0),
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
    logic [NT-1:0] fresh;
    always_comb begin
        logic [11:0] cursor, ahead;
        assume(rst_n==started);
        assume(dut.dl_up && dut.dl_active && dut.pending_tlp && dut.ready && !dut.busy);
        assume(!dut.interrupted_tlp && dut.bad==0);
        // Retry may still select a packet buffered at the older MPS.
        if (MPS<4) assume(dut.replaying);
        if (LANES<=2) assume((dut.tv>>1)==0);
        cursor=dut.seq_check.expected;
        fresh=0; ahead=0;
        for (int i=0;i<NT;i++) if (dut.tv[i]) begin
            ahead=dut.numbers[i*12+:12]-cursor;
            assume(ahead==0 || ahead[11]);
            fresh[i]=ahead==0;
            cursor=cursor+12'(fresh[i]);
        end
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
            assert(dut.accept==fresh && !dut.bad_tlp);
            assert(dut.ack_grant==dut.ack_valid);
            if (B>=16 && after_ack) assert(!dut.ack_valid);
            if (B<16 && finish) assert(dut.first_ack && !dut.queued_ack && dut.ack_grant);
            if (B<16 && (finish || dut.tail || dut.near_end)) assert(!data);
            assert(blocked<=LIMIT && credit_wait<=12/(WIDTH/8)+1);
            cover(dut.ack_grant && dut.fc_valid && dut.replaying);
            if (B<16) cover(dut.ack_grant && finish && dut.replaying &&
                            dut.seq_check.expected!=0 &&
                            dut.numbers[11:0]==dut.seq_check.expected-12'd1);
            cover(dut.fc_grant && dut.both_due);
            cover(data && dut.replaying && blocked>=(B==8 ? 10 : 3));
            if (B>=16) cover(dut.ack_grant && (&dut.tv) && (&recent[3:0]));
        end
    end
endmodule
