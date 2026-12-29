// Base 5.0 sections 2.6.1.2, 3.6.3 and 5.3.2. Check the choice on
// every available beat with arbitrary producer, timer and framer inputs.
module proof_schedule #(parameter int WIDTH=32, LANES=1) (
    input logic clk, rst_n, link_up, in_l0, tx_hold, symbol_step,
    input logic [2:0] gen,
    input logic pm_valid, ack_only,
    input logic [7:0] pm_type
);
    import pcie_dl_pkg::*;
    pcie_dl #(.LANES(LANES),.PIPE_WIDTH(WIDTH)) dut(
        .clk,.rst_n,.link_up,.in_l0,.tx_hold,.symbol_step,.gen,.link_width(5'(LANES)),.pm_valid,.ack_only,.pm_type);

    localparam logic [2:0] NONE=0, ACKNAK=1, CREDIT=2, POWER=3, DATA=4;
    logic started=0, power_turn, early_pair, nak_first, waited;
    logic [5:0] ack, fc;
    logic [1:0] burst;
    // Count uninterrupted data beats while a normal Gen1 Ack waits.
    localparam int BURST=WIDTH==32 && LANES==16 ? 2 : 12/(WIDTH/8);
    logic [3:0] stream;
    // Bound repeated Ack contention even if both updates are due.
    // Count only consecutive available beats with a replay request.
    logic [2:0] blocked;
    wire [5:0] period=gen==1 ? 12 : gen==2 ? 24 : 32;
    wire [5:0] ack_limit=gen==1 ? 6'(BURST*(WIDTH/8)) : period;
    wire prompt=dut.ack_dllp[7:0]==NAK || (dut.duplicate_due && !(dut.replaying && ack==0));
    wire enabled=in_l0 && !tx_hold;
    wire window=enabled && !(dut.replaying && dut.busy);
    wire grant=window && dut.ready;
    wire offering=grant && dut.dl_active && dut.replaying && dut.pending_tlp &&
                  !ack_only && !pm_valid && !(dut.ack_valid && dut.ack_dllp[7:0]==NAK);
    // Reference priority order for the next transmit slot.
    function automatic logic [2:0] pick(input logic data_ready);
        pick=NONE;
        if (ack_only || (pm_valid && power_turn)) begin
            if (pm_valid && dut.dl_active) pick=POWER;
            else if (data_ready) pick=DATA;
        end else if (dut.ack_valid && (prompt || ack>=ack_limit)) pick=ACKNAK;
        else if (dut.fc_valid && (burst!=0 || fc>=period || !dut.dl_active)) pick=CREDIT;
        else if (pm_valid && dut.dl_active) pick=POWER;
        else if (data_ready) pick=DATA;
        else if (!pm_valid && dut.fc_valid) pick=CREDIT;
        else if (!pm_valid && dut.ack_valid) pick=ACKNAK;
    endfunction
    logic [2:0] choice, control_choice;
    always_comb begin
        choice=pick(dut.pending_tlp);
        control_choice=pick(1'b0);
    end

    always_ff @(posedge clk) begin
        started<=1;
        if (!rst_n || !link_up || !dut.dl_active || grant) begin
            nak_first<=rst_n && link_up && dut.dl_active && grant && choice==ACKNAK &&
                       dut.ack_dllp[7:0]==NAK && dut.duplicate_due && dut.pending_tlp;
            waited<=0;
        end else if (nak_first) waited<=1;
        early_pair<=rst_n && link_up && dut.dl_active && grant && choice==CREDIT &&
                    burst==0 && fc<period && dut.both_due;
        if (!rst_n || !link_up || !offering || dut.retry.grant) blocked<=0;
        else blocked<=blocked+1'b1;
        if (rst_n && link_up && dut.dl_active && gen==1 && dut.ack_valid && !prompt &&
            !ack_only && symbol_step && grant && choice==DATA) stream<=stream+1'b1;
        else stream<=0;
        if (!rst_n || !link_up) begin
            ack<=0; fc<=0; burst<=0; power_turn<=0;
        end else begin
            if (!pm_valid) power_turn<=0;
            else if (grant) power_turn<=choice==ACKNAK || choice==CREDIT;
            if (!enabled) burst<=dut.dl_active ? 2 : 0;
            else if (!dut.fc_valid) burst<=0;
            else if (grant && choice==CREDIT)
                burst<=burst!=0 ? burst-1'b1 : 2'(dut.both_due);
            if (!dut.ack_valid || (grant && choice==ACKNAK)) ack<=0;
            else if (prompt) ack<=period;
            else if (symbol_step && ack<ack_limit) ack<=ack+6'(WIDTH/8);
            if (!dut.fc_valid || (grant && choice==CREDIT)) fc<=0;
            else if (symbol_step && burst==0 && fc<period) fc<=fc+6'(WIDTH/8);
        end
    end
    // The x16 Gen1 receiver can spend eight beats reaching the
    // arbiter. Reserve at most four more, including a missing grant.
    if (LANES==16 && WIDTH==32) begin : deadline
        logic [2:0] waiting, deferred;
        logic skipped, gap;
        // A faster PCLK can have unused slots. Frame ready is low on
        // those slots. Count only actual advances in symbol time.
        wire active=rst_n && link_up && dut.dl_active && gen==1 &&
                    enabled && !ack_only && (symbol_step || !grant);
        wire credit=active && (!symbol_step || grant) && pm_valid && !prompt &&
                    dut.fc_valid && (burst!=0 || fc>=period);
        always_ff @(posedge clk) begin
            if (!active || !dut.ack_valid || dut.ack_grant || (symbol_step && !grant && skipped)) begin
                waiting<=0; skipped<=0; gap<=0;
            end else if (symbol_step) begin
                waiting<=waiting+1'b1; skipped<=skipped || !grant;
            end else if (waiting!=0) gap<=1;
            // Continuous PM, due UpdateFC and ordinary cumulative Acks.
            if (!credit || dut.fc_grant) deferred<=0;
            else if (symbol_step) deferred<=deferred+1'b1;
        end
        always_comb if (started) begin
            // Unused PCLK slots can persist through an induction window.
            // Keep the relation between counted slots, age and the PM turn.
            if (waiting!=0) assert(ack>=4);
            if (waiting>=2) assert(ack>=8);
            if (waiting==3 && !skipped) assert(!power_turn);
            if (waiting==4) assert(skipped && !power_turn);
            if (deferred!=0 && power_turn) assert(ack==0);
            if (deferred>=2 && !power_turn) assert(ack<8);
            if (deferred==3) assert(!power_turn);
            assert(waiting<=4 && deferred<=3);
            cover(waiting==4 && active && dut.ack_grant && skipped && gap);
            cover(deferred==3 && credit && dut.ack_valid && dut.fc_grant);
        end
    end
    always_comb if (!started) assume(!rst_n);
    always_comb if (started) begin
        cover(rst_n && link_up && in_l0 && tx_hold && dut.dl_active && burst==2);
        cover(early_pair && rst_n && link_up && dut.dl_active && grant && choice==CREDIT && dut.pending_tlp);
        assert(blocked<=5);
        if (blocked==5 && offering) assert(dut.retry.grant);
        cover(rst_n && link_up && blocked==5 && offering && dut.retry.grant);
        assert(dut.ack_age==ack && dut.fc_age==fc);
        assert(stream<=BURST && stream*(WIDTH/8)<=ack);
        assert(dut.pm_turn==power_turn && burst<=2);
        assert(dut.fc_burst==(burst==2 ? 3 : burst));
        // The DLLP candidate is independent of TLP eligibility.
        assert(dut.control_valid==(control_choice!=NONE));
        // Even when data wins, the independent DLLP path already has
        // the matching 32-bit word at both the CRC input and the packer.
        assert(dut.frame.packet==dut.packet);
        if (control_choice!=NONE) begin
            assert(dut.frame.crc16.data==dut.control);
            assert(dut.frame.dl[31:0]==dut.control);
        end
        assert(dut.send_control==(choice!=DATA && choice!=NONE));
        case (control_choice)
            ACKNAK: assert(dut.control==dut.ack_dllp);
            CREDIT: assert(dut.control==dut.fc_dllp);
            POWER:  assert(dut.control=={24'b0,pm_type});
            default: ;
        endcase
        if (rst_n && link_up && grant && choice==DATA &&
            dut.frame.packet[31:0]!=dut.frame.crc16.data) begin
            cover(control_choice==ACKNAK);
            cover(control_choice==CREDIT);
        end
        assert(dut.ack_grant==(grant && choice==ACKNAK));
        // Check the first available slot, including multi-beat NAKs.
        if (nak_first && rst_n && link_up && dut.dl_active && grant && !ack_only && !pm_valid &&
            dut.ack_valid && dut.duplicate_due && dut.ack_dllp[7:0]==ACK && !dut.replaying &&
            dut.pending_tlp) begin
            assert(dut.ack_grant && !dut.retry.grant);
            cover(!waited && ack==0);
            cover(waited && dut.fc_valid && (burst!=0 || fc>=period));
        end
        assert(dut.fc_grant==(grant && choice==CREDIT));
        assert(dut.pm_ready==(grant && choice==POWER));
        assert((dut.pending_tlp && dut.retry.grant)==(grant && choice==DATA));
        assert(dut.frame.valid==(window && choice!=NONE));
        if (window && choice!=NONE) begin
            assert(dut.frame.is_dllp==(choice!=DATA));
            if (choice!=DATA) assert(choice==control_choice);
        end
        if (rst_n && link_up && grant && pm_valid && dut.dl_active && dut.ack_valid && dut.fc_valid) begin
            cover(choice==ACKNAK);
            cover(choice==CREDIT && burst==1);
            cover(choice==POWER && power_turn && !ack_only);
            cover(choice==POWER && ack_only);
        end
        cover(rst_n && link_up && grant && choice==DATA && dut.ack_valid && dut.fc_valid);
        cover(rst_n && link_up && grant && choice==DATA && dut.ack_valid && dut.duplicate_due && dut.replaying);
        cover(rst_n && link_up && gen==1 && grant && choice==ACKNAK &&
              !prompt && stream==BURST && dut.pending_tlp);
    end
endmodule
