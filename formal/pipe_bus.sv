// PIPE 5.1 sections 6.1.4, 7.2 and 8.28. Decode incoming commands
// independently and track the last write to each address until commit.
module proof_pipe_bus (
    input logic clk, rst_n, phy_status, polarity, align_blocks, eval_req,
    input logic eval_reject, eval_phase, rate_ready, elastic_reset,
    input logic [7:0] p2m,
    input logic [17:0] deemph,
    input logic [2:0] gen, tx_margin,
    input logic [11:0] peer_limits, margin_control
);
    wire [7:0] m2p;
    wire [11:0] local_limits;
    wire [1:0] margin_status;
    wire [6:0] samples;
    wire [5:0] errors;
    pcie_pipe_bus #(.DYNAMIC_PRESETS(1)) dut(.*,.pclk_rate('0),
        .tx_eq_phase(1'b0),
        .eval_done(),.eval_good(),.clear_done(),.margin_idle(),.presets_ready(),.preset_taps());

    logic started=0, running;
    logic [1:0] remaining;
    logic [3:0] command;
    logic [11:0] address;
    wire available=running || !phy_status;
    wire header=available && remaining==0;
    wire reading=remaining==1 && command==3;
    wire writing=remaining==1 && command!=3;
    wire commit=writing && command==2;
    wire [11:0] read_addr={address[11:8],p2m};
    always_ff @(posedge clk) begin
        started<=1;
        if (!rst_n) begin
            running<=0;
            remaining<=0;
        end else if (header) begin
            running<=1;
            command<=p2m[7:4];
            address[11:8]<=p2m[3:0];
            case (p2m[7:4])
                1,2: remaining<=2;
                3: remaining<=1;
                default: remaining<=0;
            endcase
        end else if (remaining!=0) begin
            remaining<=remaining-1'b1;
            if (remaining==2) address[7:0]<=p2m;
        end
    end

    logic [135:0] value;
    logic [7:0] expected;
    // An independent table also checks that other 12-bit addresses
    // cannot change the register image or respond with a stale byte.
    function automatic logic [4:0] slot(input logic [11:0] addr);
        case (addr)
            12'h400: return 14;
            12'h401: return 15;
            12'h402: return 16;
            12'h403: return 6;
            12'h404: return 7;
            12'h405: return 8;
            12'h406: return 9;
            default: return addr<14 ? addr[4:0] : 5;
        endcase
    endfunction
    for (genvar i=0;i<17;i++) begin : track
        localparam logic [7:0] STROBE=i==0 ? 3 : i==3 ? 1 : 0;
        wire hit=writing && i!=5 && slot(address)==i;
        logic pending;
        logic [7:0] data;
        always_ff @(posedge clk) begin
            if (!rst_n) begin
                pending<=0; value[8*i+:8]<=0;
            end else begin
                if (hit) data<=p2m;
                if (commit) pending<=0;
                else if (hit) pending<=1;
                if (commit && (hit || pending)) value[8*i+:8]<=hit ? p2m : data;
                else value[8*i+:8]<=value[8*i+:8] & ~STROBE;
            end
        end
        always_comb if (started && rst_n) begin
            if (i!=5) assert(dut.dirty[i]==pending);
            else assert(!pending && value[8*i+:8]==0);
            if (pending) assert(dut.shadow[8*i+:8]==data);
            else assert(((dut.shadow[8*i+:8]^value[8*i+:8]) & ~STROBE)==0);
        end
    end

    // A PHY initiator serializes requests, with at most one write group
    // or read outstanding. Its reply can collide with a MAC write of
    // up to three contiguous commands (nine cycles), even during ACK wait.
    logic group, ack, reply, send_data;
    logic [3:0] age;
    wire idle=dut.tx_state==0;
    wire response=idle && reply;
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            group<=0; ack<=0; reply<=0; send_data<=0; age<=0;
        end else begin
            if (writing) group<=!commit;
            if (reading) expected<=value[8*slot(read_addr)+:8];
            ack<=commit || (ack && !idle);
            reply<=reading || (reply && !idle);
            send_data<=response;
            age<=(ack || reply) && !idle ? age+1'b1 : 0;
        end
    end

    // The only three-register write group is TxDeemph. Save its value
    // when dispatched and check all nine M2P bytes against that image.
    logic [3:0] beat;
    logic [17:0] taps;
    logic handover;
    wire begin_fir=running && idle && !ack && !reply && !dut.waiting && rate_ready &&
                   !dut.reset_pending && align_blocks==dut.prev_align && polarity==dut.prev_polarity &&
                   !(dut.query && dut.posted==0) && !dut.block_taps && taps!=deemph;
    wire [23:0] bytes={2'b0,taps[17:12],2'b0,taps[11:6],2'b0,taps[5:0]};
    wire [1:0] slot_fir=beat<=3 ? 0 : beat<=6 ? 1 : 2;
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            beat<=0; taps<=1; handover<=0;
        end else begin
            handover<=idle && !rate_ready;
            if (begin_fir) begin
                beat<=1; taps<=deemph;
            end else if (beat==10) begin
                if (header && p2m[7:4]==5) beat<=0;
            end else if (beat!=0) beat<=beat+1'b1;
        end
    end

    always_comb if (started && rst_n) begin
        if (handover) assert(idle || send_data);
        assert(beat<=10 && dut.prev_deemph==taps);
        assert(dut.writing_taps==(beat!=0));
        if (beat!=0 || taps!=deemph) assert(!dut.presets_ready);
        if (beat==10) begin
            assert(running && dut.addr==12'h404 && dut.waiting && (idle || send_data));
            cover(ack && header && p2m[7:4]==5 && deemph!=taps && !rate_ready);
        end else if (beat!=0) begin
            assert(running && !dut.waiting);
            assert(dut.addr==12'h402+slot_fir && dut.left==3-slot_fir);
            assert(dut.payload==(bytes>>(8*slot_fir)));
            assert(dut.tx_state==beat-3*slot_fir);
            case (beat)
                1,4: assert(m2p==8'h14);
                7: assert(m2p==8'h24);
                2,5,8: assert(m2p==2+slot_fir);
                default: assert(m2p==bytes[8*slot_fir+:8]);
            endcase
            cover(beat==9 && deemph!=taps && !rate_ready);
        end else if (!idle && !send_data && dut.left>1)
            assert(dut.left==2 && (dut.addr<=1 || dut.addr==12'h406));
    end

    wire [3:0] cycles_left=idle ? 0 : send_data ? 1 : 4'(3*dut.left+1-dut.tx_state);
    always_comb begin
        if (!started) assume(!rst_n);
        if (header && p2m[7:4]>=1 && p2m[7:4]<=3) begin
            assume(!(ack || reply || send_data));
            if (p2m[7:4]==3) assume(!group);
        end
        if (started && rst_n) begin
            assert(dut.bus_ready==running && remaining<3);
            assert(dut.rx_state==(remaining==0 ? 0 : remaining==2 || reading ? 1 : 2));
            if (remaining!=0) begin
                assert(running && command>=1 && command<=3 && command==dut.opcode);
                assert(!(ack || reply || send_data));
                if (remaining==2 || reading) assert(dut.page==address[11:8]);
                if (remaining==2) assert(command!=3);
                if (writing) assert(dut.idx==slot(address));
            end
            assert(dut.live==value && margin_status==value[1:0]);
            assert(samples==value[14:8] && errors==value[21:16]);
            assert(local_limits==(gen==3 ? {value[61:56],value[53:48]} :
                                  gen==4 ? {value[77:72],value[69:64]} :
                                           {value[109:104],value[101:96]}));
            assert(dut.ack_pending==ack && dut.read_pending==reply);
            assert(send_data==(dut.tx_state==4));
            assert($onehot0({ack,reply,send_data}));
            assert(dut.tx_state<=4);
            if (!running) assert(idle && !ack && !reply && m2p==0);
            if (!idle && !send_data) assert(dut.left!=0);
            if (idle) begin
                assert(m2p==(ack ? 8'h50 : reply ? 8'h40 : 0));
                cover(ack && dut.waiting);
                cover(reply && dut.waiting);
            end
            if (reply) assert(dut.read_byte==expected);
            if (send_data) assert(m2p==expected);
            if (ack || reply) assert(5'(age)+cycles_left<=9);
            cover(ack && age==9);
            cover(reply && age==9);
            cover(commit && address==12'h406 && dut.dirty[8] &&
                  dut.shadow[69:64]!=value[69:64] && p2m[5:0]!=value[77:72]);
        end
    end
endmodule
