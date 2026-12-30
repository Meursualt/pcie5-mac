module tb_controller #(
    parameter int N=1, RP_LANES=N, EP_LANES=N,
    parameter int CONNECTED=RP_LANES<EP_LANES ? RP_LANES : EP_LANES,
    parameter int W=32, G=5, FLOOR=62500, MANAGE=0, PAYLOAD=128, POWER_CYCLE=0,
    parameter int RP_INVERT=0, EP_INVERT=0, WRITE_COUNT=0, LOSS_OVERFLOW=0,
    parameter bit LATE_INVERT=0, CHECK_HINTS=0, EARLY_WAKE=0, REMOTE_WAKE=EARLY_WAKE, PM_RESTART=0, PM_POLL=0, WINDOW_GUARD=0,
    parameter int RP_MAX=G, EP_MAX=G, BOOT_SPEED=0, RP_CPL=64,
    parameter int F1=0, F2=0, F3=0, F4=0, EQ_RTT=500,
    parameter bit ALL_RATES=0, EQ_REPAIR=0, SEQUENTIAL=0, FAULT=0, WIRE_ERRORS=0,
    parameter bit REVERSE=0, TRACE=0, POWER=1, HOST_TIMING=0, HOST_ENUM=0, STRESS=0, EQ_CHANGE=0,
    parameter bit STREAM_MSI=0, POSTED_BYPASS=0, RP_PRECODE=!EQ_CHANGE, EP_PRECODE=!EQ_CHANGE, RETRY_EQ=0, REJOIN=0, LANE_LOSS=REJOIN,
    parameter bit MARGIN_DWELL=0,
    parameter int L1_TIMER_PORT=-1,
    parameter bit EARLY_EB=0,
    parameter int RP_DELAY=0, LOSS_WAIT=32, LOSS_FULL=-1
);
    timeunit 1ps;
    timeprecision 1ps;
    import pcie_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int EXPECTED_MSI=1+(STREAM_MSI ? WRITE_COUNT : 0);
    localparam int TOTAL_MSI=EXPECTED_MSI+int'(HOST_ENUM && POWER && POWER_CYCLE!=0);
    localparam int FASTEST=RP_MAX<EP_MAX ? RP_MAX : EP_MAX;
    localparam int COMMON=BOOT_SPEED!=0 && BOOT_SPEED<FASTEST ? BOOT_SPEED : FASTEST;
    localparam bit RESET_TEST=MANAGE==2 || MANAGE==10;
    localparam bit DROP_MARGIN=MANAGE==4 && COMMON>=4;
    localparam bit RETIMER_TEST=(RESET_TEST && FASTEST>=4) || DROP_MARGIN;
    localparam int PINS=RP_LANES>EP_LANES ? RP_LANES : EP_LANES;
    localparam int RM=12'h1e8+4*(CONNECTED-1);
    localparam int EM=12'h1e8+4*(REVERSE ? EP_LANES-1 : 0);
    localparam int EP_PIN=REVERSE ? EP_LANES-CONNECTED : CONNECTED-1;
    localparam int D=PINS*W, B=D/8;
    localparam int POLICY_DW=PAYLOAD>128 ? 64 : 1;
    localparam int APP_W=8*PAYLOAD, MPS_CODE=$clog2(PAYLOAD/128);
    localparam int BAD_LANE=CONNECTED>=4 ? 2 : CONNECTED-1;
    localparam logic [47:0] HINTS=48'o0123456012345601;
    localparam logic [PINS-1:0] ATTACHED={PINS{1'b1}}>>(PINS-CONNECTED);
    // Gen1 32-bit PIPE skips 125 MHz. Size Detect timers using the
    // selected clock, including that discontinuity in Table 3-1.
    localparam int MIN1=(F1>0 ? F1 : FLOOR)/62500;
    localparam int SCALE=W==32 && MIN1==2 ? 4 : MIN1>32/W ? MIN1 : 32/W;
    // The Gen1 32-bit minimum skips 125 MHz. Higher generations use
    // their native clock or the selected floor, unless explicitly set.
    function automatic int expected_khz(input logic [2:0] speed);
        int chosen, native;
        case (speed)
            1: chosen=62500*SCALE;
            2: chosen=F2;
            3: chosen=F3;
            4: chosen=F4;
            default: chosen=32000000/W;
        endcase
        native=(2000000/W)<<(speed-1);
        return chosen!=0 ? chosen : native<FLOOR ? FLOOR : native;
    endfunction
    localparam int SAMPLED=MARGIN_DWELL && COMMON>=4 ?
        (COMMON==5 ? 32000000 : 16000000)/expected_khz(COMMON) : 0;
    // A cold partial Detect can precede the two full lock timeouts of
    // width repair. Budget it separately from reset and Beacon probes.
    localparam int WAKE_WAITS=REMOTE_WAKE && POWER && !POWER_CYCLE ?
        int'(CONNECTED<RP_LANES)+int'(CONNECTED<EP_LANES) : 0;
    localparam int DETECT_WAITS=(CONNECTED<PINS ? (RESET_TEST || MANAGE==23 ? 3 : 1) : 0)+WAKE_WAITS;
    localparam int INITIAL_VISITS=COMMON<3 ? 0 : COMMON==5 && !SEQUENTIAL ? 1 : COMMON-2;
    localparam logic [63:0] BASE=64'h1_90000000;
    // The external host assigns a 32-bit target. Exercise 4-DW MSI
    // writes in the directed setup by locating the vector above 4 GiB.
    localparam logic [63:0] EP_MSI=HOST_ENUM ? 64'hfee00000 : 64'h1_fee00000;
    bit clk, rst_n, wake, turn_off, csr_write, irq, restore_link;
    bit delay_host_response, abort_host_response;
    bit stopped;
    bit [2:0] expected_swing[2];
    localparam int RP_ZERO=LANE_LOSS ? CONNECTED/2 : 0;
    localparam int EP_ZERO=REVERSE ? PINS-1-RP_ZERO : RP_ZERO;
    bit [RP_LANES-1:0] rp_activity;
    bit [EP_LANES-1:0] ep_activity;
    wire [1:0] stop_ok, wake_req;
    bit [11:0] csr_addr;
    bit [3:0] cfg_be=15;
    bit [15:0] cfg_target=16'h0100;
    bit [31:0] csr_wdata;
    bit [1:0] req_valid, rsp_ready;
    bit [2:0] req_op[2];
    bit [63:0] req_addr[2];
    bit [10:0] req_len[2];
    bit [15:0] cookie[2];
    bit [APP_W-1:0] req_data[2];
    wire [1:0] link, l0, dl, req_ready, req_error, rsp_valid, rsp_last, irq_ready, ack, d3;
    wire [1:0] root_irq;
    wire [PINS-1:0] detect[2], tx_idle[2], tx_valid[2], tx_start[2];
    wire [D-1:0] tx_data[2];
    wire [B-1:0] tx_k[2];
    wire [PINS*2-1:0] tx_header[2];
    wire [3:0] rate[2], power[2], errors[2];
    wire [5:0] state[2];
    wire [2:0] gen[2], rsp_status[2];
    wire [4:0] width[2];
    wire [10:0] rsp_len[2];
    wire [12:0] rsp_bytes[2];
    wire [6:0] rsp_lower[2];
    wire [15:0] bdf[2], rsp_cookie[2];
    wire [31:0] csr_rdata[2];
    wire [63:0] bar0[2];
    wire [APP_W-1:0] rsp_data[2];
    int drained=0, window_writes=0, cycles=0, stage=0, last_progress=0, msi_seen=0;
    bit [D-1:0] inject_idle;
    bit one_way_loss, received_off, loss_reported;
    bit [RP_LANES-1:0] filled;
    int rate_recovery_cycles, host_cycles, eq_wait_cycles;
    int frame_faults;
    bit rollover_seen, recovered;
    logic [11:0] original_seq;
    int bad_packets, bad_controls, naks, timeouts, replays, duplicates, accepted_writes;
    int blocked_writes;
    int full_writes[2];
    int first_cycle[2], last_cycle[2], delivered[2];
    int interruptions;
    bit [1:0] inject_buffer, early_buffer, code_seen;
    if (EARLY_EB && (MANAGE!=16 || COMMON!=1)) initial $fatal(1,"EARLY_EB needs Gen1 MANAGE=16");
    bit [2:0] buffer_code;
    int buffer_events[2], buffer_resets[2];
    int updates[2][2];
    int root_vectors, expected_vectors;
    bit [1:0] saw_control, doorbell;
    int eq_entries[2];
    function automatic logic [63:0] write_target(input int sender, index);
        return (sender==0 ? BASE : 64'h42001000)+64'((index*PAYLOAD)%4096);
    endfunction
    function automatic logic [APP_W-1:0] write_data(input int sender, index);
        for (int i=0;i<PAYLOAD/4;i++) write_data[32*i+:32]={sender[0],index[20:0],i[9:0]};
    endfunction
    wire [1:0] retimer_count=stage==10 ? 1 : stage==11 ? 0 : 3;
    // During Hot Reset the RP can return to Gen1 long before the EP.
    if (MANAGE==23) assign clk=port[0].pclk;
    else always begin : drive_pclk
        int half_period;
        half_period=rst_n ? 8000>>port[0].dut.timer_pclk : 8000/SCALE;
        #(half_period);
        if (!stopped) clk=1;
        #(half_period); clk=0;
    end
    for (genvar p=0;p<2;p++) begin : port
        localparam int R=1-p, L=p==0 ? RP_LANES : EP_LANES;
        // The channel is sized to the larger port. Reversed cabling
        // starts at the highest numbered pin on the Endpoint.
        localparam int S=p==1 && REVERSE ? PINS-L : 0;
        localparam int K=W/8;
        localparam logic [PINS-1:0] PRESENT=p==1 && REVERSE ? ATTACHED<<(PINS-CONNECTED) : ATTACHED;
        localparam logic [L-1:0] LOCAL_PRESENT=PRESENT[S+:L];
        localparam logic [PINS-1:0] HIGH_HALF=ATTACHED & ~(ATTACHED>>(CONNECTED/2));
        localparam logic [PINS-1:0] SURVIVE=p==1 && REVERSE ? PRESENT & (PRESENT>>(CONNECTED/2)) : HIGH_HALF;
        wire [L-1:0] expected_lanes=LANE_LOSS && width[p]==CONNECTED/2 ?
                                    SURVIVE[S+:L] : LOCAL_PRESENT;
        wire [L-1:0] det, idle, send, start, clock_ack, term;
        wire [L-1:0] activity=p==0 ? L'(rp_activity) : L'(ep_activity);
        wire [L*W-1:0] data;
        wire [L*K-1:0] keys;
        wire [L*2-1:0] header;
        wire root_msi_write;
        wire [63:0] root_msi_address;
        wire [31:0] root_msi_data;
        assign detect[p]=PINS'(det)<<S;
        assign tx_idle[p]=~(PINS'({~idle})<<S);
        assign tx_valid[p]=PINS'(send)<<S;
        assign tx_start[p]=PINS'(start)<<S;
        assign tx_data[p]=D'(data)<<(S*W);
        assign tx_k[p]=B'(keys)<<(S*K);
        assign tx_header[p]=(2*PINS)'(header)<<(2*S);
        wire [PINS-1:0] phy_status, rx_valid, rx_data_valid, rx_start, rx_idle;
        wire [PINS-1:0] pclk_change_ok, pclk_change_ack;
        assign pclk_change_ack=PINS'(clock_ack)<<S;
        wire [4:0] pclk_rate;
        wire clock_request;
        logic clock_switched;
        wire pclk;
        if (MANAGE==23) begin
            pipe_test_clock divider(.rst_n,.clock_request,.pclk_rate,
                .timer_pclk(dut.timer_pclk),.pclk,.clock_switched);
        end else begin
            assign pclk=clk;
            always @(posedge pclk) clock_switched<=clock_request;
        end
        time last_edge;
        always @(posedge pclk) last_edge<=$time;
        wire [PINS*3-1:0] rx_status;
        localparam int EB_PIN=p==1 && REVERSE ? L-1-BAD_LANE : BAD_LANE;
        wire [L-1:0] early_idle=L'(early_buffer[p])<<EB_PIN;
        bit [2:0] resetting;
        wire [B-1:0] rx_k;
        wire legacy_decode=COMMON<3 && buffer_code==4;
        wire inject=inject_buffer[p] && rx_valid[S+EB_PIN] && rx_data_valid[S+EB_PIN] &&
                    (!legacy_decode || !rx_k[(S+EB_PIN)*K]);
        wire substitute=inject && legacy_decode;
        // PIPE 8.15.1. Replace the first symbol with EDB. The receiver
        // reports the physical Lane now and preserves byte order in deskew.
        bit expect_frame;
        always @(posedge pclk)
            expect_frame<=stage==38+p && legacy_decode && dut.data_valid &&
                          dut.k_out[BAD_LANE] && dut.data_out[8*BAD_LANE+:8]==RX_ERROR_K;
        wire eb_event=inject || resetting!=0;
        wire [L-1:0] feedback=resetting!=0 ? L'(1)<<EB_PIN : 0;
        wire [L-1:0] valid_data=rx_data_valid[S+:L] | feedback;
        wire [3*L-1:0] port_status;
        for (genvar j=0;j<L;j++) begin
            // Poison unused slots and inactive lanes while testing L0.
            wire ignored=MANAGE==16 && l0[p] && (!LOCAL_PRESENT[j] || !valid_data[j]);
            assign port_status[3*j+:3]=j==EB_PIN && eb_event ? buffer_code :
                                       ignored ? 3'b101 : rx_status[3*(S+j)+:3];
        end
        wire [D-1:0] rx_data;
        wire [L*W-1:0] corrected;
        wire [PINS*2-1:0] rx_header;
        wire [L*8-1:0] m2p,p2m;
        wire [D-1:0] channel_data, training_data, eq_data;
        wire [2*PINS-1:0] channel_header;
        wire [B-1:0] channel_keys;
        if (p==1 && EQ_CHANGE) begin : change_preset
            // After Phase 2, make a valid, but different, TS1 preset
            // echo. Change the field and its parity in the wire payload.
            int offset;
            bit change;
            always @(posedge pclk) begin
                if (!tx_idle[R][0] && tx_valid[R][0]) begin
                    if (tx_start[R][0]) begin
                        offset<=W;
                        change<=stage==0 && gen[R]==COMMON && state[R]==RC_LOCK && port[0].dut.phy.eq_done[COMMON-3] &&
                                tx_header[R][1:0]==HDR_OS && tx_data[R][7:0]==TS1;
                    end else offset<=offset+W;
                end
            end
            assign eq_data=tx_data[R] ^ (change && !tx_start[R][0] ?
                D'((128'h00000000_00008000_00080000_00000000>>offset) & W'(-1)) : '0);
        end else assign eq_data=tx_data[R];
        if (RETIMER_TEST) begin : retimer
            // Insert Retimer Present at symbol 5 on just the last logical
            // lane. After Link Disable the first seven TS2s still say two.
            localparam int PIN=R==1 && REVERSE ? PINS-CONNECTED : CONNECTED-1;
            localparam int POS=PIN*W+(5%K)*8+4;
            wire control=state[R]==CFG_COMPLETE && gen[R]==1 && port[R].dut.phy.sent==OS_TS2 &&
                         port[R].dut.phy.block_offset==5/K*K;
            wire [1:0] flags=stage==11 && port[R].dut.phy.training.count<7 ? 3 : retimer_count;
            wire [3:0] offset=port[R].dut.phy.block_offset;
            bit [31:0] response;
            // Retimer Y returns Receiver 4 after seeing the broadcast.
            // Convert upstream No Command 9c381978 to 55140578/0f141e78
            // including Margin CRC and parity. Preserve Data Parity bits.
            always @(posedge pclk)
                if (!dl[1]) response<=0;
                else if (p==0 && port[1].dut.rx_margin_valid[EP_PIN])
                    case (port[1].dut.rx_margin_cmd[15*EP_PIN+:15])
                        {8'h55,7'h10}: response<=32'hc92c1c00;
                        {8'h0f,7'h10}: response<=32'h932c0700;
                        {8'h88,7'h0a}: response<=32'h8bb20a00;
                        default: response<=0;
                    endcase
            // Hold Receiver 2's report until the Control SKP before SDS.
            wire release_reply=stage!=8 || state[R]==RC_IDLE;
            wire [W-1:0] edit=release_reply && port[R].dut.phy.sent==OS_CTL && offset>=12 ?
                               W'(response>>(8*offset[1:0])) : 0;
            assign training_data=eq_data ^ (control ? D'(flags)<<POS : D'(edit)<<(PIN*W));
        end else if (MANAGE==12) begin : withdraw
            // Model both ends losing the peer's faster rates only
            // during the first Gen1 negotiation. Keep speed_change.
            wire ts=port[R].dut.phy.sent==OS_TS1 || port[R].dut.phy.sent==OS_TS2;
            wire edit=stage==29 && gen[R]==1 && ts && port[R].dut.phy.block_offset==4;
            assign training_data=edit ? eq_data & ~{PINS{W'(8'h3c)}} : eq_data;
        end else assign training_data=eq_data;
        wire [D-1:0] idle_mask=p==1 ? inject_idle : 0;
        if (WIRE_ERRORS && COMMON>=3 && p==1 && CONNECTED<=4) begin : bad_sync
            // The first header may arrive before the skew buffer has
            // released STP. Target the second header within the 128 B write.
            bit [1:0] left;
            wire new_block=tx_start[R][BAD_LANE] && tx_valid[R][BAD_LANE];
            wire flip=left==1 && new_block;
            always @(posedge pclk) begin
                if (stage==17 && port[R].dut.dl.retry.fresh) left<=2;
                else if (new_block && left!=0) left<=left-1'b1;
            end
            assign channel_header=tx_header[R] | (flip ? (2*PINS)'(3)<<(2*BAD_LANE) : 0);
        end else assign channel_header=tx_header[R];
        if (WIRE_ERRORS) begin : perturb
            // Offset 32 is inside the MWr data. Offset 4 is inside the
            // return Ack. Apply the error after scrambling and precoding.
            localparam int INDEX=p==1 ? 32 : 4;
            localparam int BEAT=INDEX/(CONNECTED*W/8);
            localparam int PIN=p==0 && REVERSE ? PINS-1-INDEX%CONNECTED : INDEX%CONNECTED;
            localparam int POS=PIN*W+8*((INDEX/CONNECTED)%(W/8));
            int left, flips;
            wire first=p==1 ? ((stage==14 && flips==0) || (stage==17 && COMMON<3)) && port[R].dut.dl.retry.fresh :
                stage==15 && flips<4 && port[R].dut.dl.ack_grant && port[R].dut.dl.ack_dllp[7:0]==0;
            wire flip=port[R].dut.tx_take && (BEAT==0 ? first : left==1);
            always @(posedge pclk) begin
                if (first) left<=BEAT;
                else if (port[R].dut.tx_take && left!=0) left<=left-1;
                if (flip) flips<=flips+1;
            end
            wire [7:0] delta=stage==17 ? training_data[POS+:8]^PAD : 1;
            assign channel_data=training_data ^ idle_mask ^ (flip ? D'(delta)<<POS : 0);
            assign channel_keys=tx_k[R] | (flip && stage==17 ? B'(1)<<(POS/8) : 0);
        end else begin
            assign channel_data=training_data ^ idle_mask;
            assign channel_keys=tx_k[R];
        end
        if (p==1 && POWER) begin : wake_updates
            bit [1:0] missing;
            int elapsed;
            always @(posedge pclk) begin
                if (!rst_n || !dl[p]) missing<=0;
                else if (state[p]==L1_IDLE) begin
                    missing<=3;
                    elapsed<=0;
                end else if (l0[p] && |missing) begin
                    if (elapsed>4000) $fatal(1,"late UpdateFC after L1, missing %b",missing);
                    elapsed<=elapsed+(64>>pclk_rate);
                    if (dut.dl.fc_grant && dut.dl.fc_dllp[7:5]==3'b100) begin
                        missing[dut.dl.fc_dllp[4]]<=0;
                        if (missing==(2'b01<<dut.dl.fc_dllp[4]))
                            $display("PASS L1 exit: both UpdateFCs started by %0d ps",elapsed*250);
                    end
                end
            end
        end
        wire mem_p_valid, mem_np_valid, mem_np_write, mem_np_io, mem_rsp_ready;
        wire [10:0] mem_p_len, mem_np_len;
        wire [3:0] mem_p_first_be, mem_p_last_be, mem_np_first_be, mem_np_last_be;
        wire [63:0] mem_p_addr, mem_np_addr;
        wire is_msi=p==0 && mem_p_addr==EP_MSI;
        wire [APP_W-1:0] mem_p_data;
        bit mem_rsp_valid;
        wire response_offer=mem_rsp_valid && !(p==0 && delay_host_response);
        bit [APP_W-1:0] mem_rdata;
        bit [31:0] ram[0:1023];
        wire mem_p_ready=stage!=35 && (p==0 ? stage!=33 : stage!=23 && stage!=42) && cycles%7!=1 && cycles%7!=3;
        wire mem_np_ready=stage!=24 && cycles%5!=2;
        wire aligned=MANAGE!=23 || dut.timer_pclk==port[R].dut.timer_pclk;
        pipe_channel #(.N(PINS),.W(W),.REVERSE(REVERSE),.HANDSHAKE_ALL_RATES(ALL_RATES),
                      .EXTRA_DELAY(p==1 ? RP_DELAY : 0)) channel(
            .clk(pclk),.rst_n,.wake,.present(one_way_loss && p==0 ? HIGH_HALF : PRESENT),
            .local_rate(rate[p]),.local_power(power[p]),
            .pclk_rate,.pclk_change_ok,.pclk_change_ack,
            .remote_rate(rate[R]),.remote_power(power[R]),.detect(detect[p]),
            .tx_idle(tx_idle[R]),.tx_valid(aligned ? tx_valid[R] : '0),.tx_start(aligned ? tx_start[R] : '0),
            .tx_header(channel_header),.tx_data(channel_data),.tx_k(channel_keys),.eval_req({PINS{1'b0}}),
            .phy_status,.rx_valid,.rx_data_valid,.rx_start,.rx_idle,.rx_status,.rx_data,.rx_k,.rx_header);
        for (genvar j=0;j<L;j++) begin : lane
            localparam bit SWAP=LOCAL_PRESENT[j] && (p==0 ? RP_INVERT[j] : EP_INVERT[j]);
            wire polarity;
            // Before correction the test PHY delivers complementary
            // training identifiers on a pair with swapped P/N wires.
            for (genvar k=0;k<K;k++) begin : symbol
                localparam int Q=(S+j)*K+k;
                wire [7:0] sym=rx_data[8*Q+:8];
                wire training=state[p]==POLL_CONFIG || state[p]==POLL_ACTIVE;
                wire flip=training && (polarity!=SWAP) && !rx_k[Q] &&
                          (sym==TS2_ID || (!LATE_INVERT && sym==TS1_ID));
                assign corrected[8*(j*K+k)+:8]=substitute && j==EB_PIN && k==0 ? EDB : flip ? ~sym : sym;
            end
            always @(posedge pclk) if (state[p]==CFG_WIDTH_START && polarity!==SWAP)
                $fatal(1,"p%0d lane%0d PHY polarity %b expected %b",p,j,polarity,SWAP);
            // Tune both the original Lane 0 and its successor after a width loss.
            localparam bit TUNE=j==(p==1 && REVERSE ? L-1 : 0) ||
                                (LANE_LOSS && S+j==(p==0 ? RP_ZERO : EP_ZERO));
            localparam int FAILS=RETRY_EQ && TUNE ? p+1 : 0;
            pipe_sideband #(.REJECT_EVALS(FAILS),.SAMPLE_BITS(SAMPLED)) bus(
                .clk(pclk),.rst_n,.link_up(link[p]),.gen(gen[p]),.m2p(m2p[j*8+:8]),
                .p2m(p2m[j*8+:8]),.polarity);
            if (MANAGE==16) begin : buffer_test
                wire request=bus.phase==2 && bus.commit && bus.addr==8 && m2p[8*j+1];
                if (j==EB_PIN) begin
                    // Report the same 1xx status for five clocks during
                    // the PHY reset. It must not initiate another reset.
                    always @(posedge pclk) begin
                        if (request) begin
                            if (stage!=38+p || buffer_code==4 || buffer_resets[p]>=buffer_events[p])
                                $fatal(1,"unexpected elastic reset p%0d",p);
                            if (EARLY_EB) $display("p%0d lane %0d 008h reset after RxStatus %b",p,j,buffer_code);
                            buffer_resets[p]<=buffer_resets[p]+1;
                            resetting<=5;
                        end else if (resetting!=0) resetting<=resetting-1'b1;
                    end
                end else always @(posedge pclk) if (request) $fatal(1,"elastic reset on lane %0d",j);
            end
            if (MANAGE==11 && LOCAL_PRESENT[j]) begin : requalification
                // The first Gen5 visit precedes both intermediate rates.
                // Require a fresh PHY evaluation on every subsequent visit.
                always @(posedge pclk) if (stage==28 && l0[p]) begin
                    if (bus.evaluations[3]!=(eq_entries[p]>=2 ? FAILS+1 : 0) ||
                        bus.evaluations[4]!=(eq_entries[p]>=3 ? FAILS+1 : 0) ||
                        bus.evaluations[5]!=(eq_entries[p]>=4 ? FAILS+2 : FAILS+1))
                        $fatal(1,"p%0d lane%0d missing evaluation on visit %0d",p,j,eq_entries[p]);
                end
            end
            if (MANAGE==7 || (MANAGE==22 && p==0 && LOCAL_PRESENT[j])) begin : output_swing
                int elapsed;
                bit [2:0] applied;
                // Of the 192 ns in Base 5.0, PIPE 8.7 allows the PHY
                // 128 ns. Observe the committed value on every lane.
                wire [2:0] target=expected_swing[p];
                always @(posedge pclk) if (!rst_n) begin
                    elapsed<=0;
                    applied<=0;
                end else if (MANAGE==22 ? stage==0 : stage==25 || stage==6) begin
                    if (MANAGE==22 && l0[p] && gen[p]==COMMON && applied!==target)
                        $fatal(1,"RP lane%0d missing initial TxMargin commit",j);
                    if (state[p]==RC_LOCK && dut.drive_margin!==target)
                        $fatal(1,"p%0d wrong TxMargin entering RcvrLock",p);
                    if (bus.phase==2 && bus.addr==12'h408) begin
                        if (!bus.commit || m2p[8*j+:8]!==8'(target) ||
                            (!elapsed && state[p]!=RC_LOCK))
                            $fatal(1,"p%0d lane%0d TxMargin commit",p,j);
                        applied<=m2p[8*j+:3];
                        if (j==0 || MANAGE==22) $display("TxMargin p%0d lane%0d Gen%0d code %0d in %0d clocks",
                            p,j,gen[p],target,elapsed+1);
                        elapsed<=0;
                    end else if (elapsed || (state[p]==RC_LOCK && applied!=target)) begin
                        if (elapsed+1>=(4<<pclk_rate)) $fatal(1,"TxMargin missed 64 ns");
                        elapsed<=elapsed+1;
                    end
                end
            end
            if (RETRY_EQ && LOCAL_PRESENT[j]) begin : tuning
                int epoch;
                bit [3:0] trial;
                wire requesting=state[p]==(p==0 ? EQ3 : EQ2);
                wire [3:0] preset=dut.phy.eq[31*j+3+:4];
                always @(posedge pclk) begin
                    if (!requesting) epoch<=0;
                    else if (start[j] && send[j] && dut.phy.sent==OS_TS1 &&
                             (!epoch || preset!=trial)) begin
                        epoch<=cycles; trial<=preset;
                    end
                    if (requesting && dut.eval_req[j] && (!epoch || preset!=trial ||
                        ((cycles-epoch)*16 < ((EQ_RTT+500)<<pclk_rate)) ||
                        ((cycles-epoch)*16 < (1000<<pclk_rate))))
                        $fatal(1,"p%0d lane%0d Gen%0d early evaluation",p,j,gen[p]);
                end
                // A repair at the same speed starts again at P4 even if
                // this lane's first EQ visit finished at P5 or P6.
                wire repaired=EQ_CHANGE && EQ_REPAIR && gen[p]==COMMON && eq_entries[p]>INITIAL_VISITS;
                always @(posedge pclk) if (EQ_CHANGE && EQ_REPAIR && stage==1 && state[p]==EQ1 &&
                    (preset!==4 || dut.tx_deemph[18*j+:18]!=={6'd0,6'd40,6'd0}))
                    $fatal(1,"p%0d lane%0d Gen%0d restart preset %0d",p,j,gen[p],preset);
                // Retired physical lanes return to P4 without a fresh FOM.
                wire [17:0] expected_taps=!TUNE || !expected_lanes[j] || repaired ? {6'd0,6'd40,6'd0} :
                    p==0 ? {6'd0,6'd35,6'd5} : {6'd0,6'd36,6'd4};
                always @(posedge pclk) if (l0[p] && gen[p]>=3 && (MANAGE!=11 || stage!=28) &&
                    (bus.evaluations[gen[p]]!=FAILS+1+int'(repaired) || bus.taps!==expected_taps))
                    $fatal(1,"p%0d lane%0d Gen%0d FOM count %0d taps %h expected %h",
                        p,j,gen[p],bus.evaluations[gen[p]],bus.taps,expected_taps);
            end
        end
        pcie_controller #(.L1_100MS_TIMEOUT(p==L1_TIMER_PORT),.ASYNC_DETECT(REMOTE_WAKE),.LANES(L),.PIPE_WIDTH(W),.MAX_GEN(p==0 ? RP_MAX : EP_MAX),.PCLK_MIN_KHZ(FLOOR),
            .EQ_ROUND_TRIP_NS(EQ_RTT),.GEN3_RX_HINTS(p==0 && CHECK_HINTS ? HINTS[3*L-1:0] : {3*L{1'b0}}),
            .PCLK_GEN1_KHZ(F1),.PCLK_GEN2_KHZ(F2),.PCLK_GEN3_KHZ(F3),.PCLK_GEN4_KHZ(F4),
            .HANDSHAKE_ALL_RATES(ALL_RATES),.MAX_PAYLOAD(PAYLOAD),
            .GEN4_TIME_STEPS(8),.GEN4_TIME_RANGE(25),.GEN4_VOLT_STEPS(p==0 ? 32 : 0),
            .GEN5_TIME_STEPS(63),.GEN5_TIME_RANGE(50),.GEN5_VOLT_STEPS(127),.GEN5_VOLT_RANGE(45),
            .ROOT_PORT(p==0),.ROOT_ID(HOST_ENUM ? 16'h0008 : 0),.TAGS(POSTED_BYPASS ? 16 : 8),
            .CPL_DEPTH(p==0 ? RP_CPL : 64),.REQUEST_PRECODE(p==0 ? RP_PRECODE : EP_PRECODE)) dut(
            .clk(pclk),.rst_n,.enable(1'b1),.wake(restore_link && p==(MANAGE==18 || REMOTE_WAKE)),
            .phy_status(phy_status[S+:L]),.rx_valid(rx_valid[S+:L] | feedback),.rx_data_valid(valid_data),
            .rx_start_block(rx_start[S+:L]),.rx_elec_idle((rx_idle[S+:L] & ~activity) | early_idle),.rx_termination(term),
            .pclk_rate,.pclk_change_ok(pclk_change_ok[S+:L]),.pclk_change_ack(clock_ack),
            .clock_request,.clock_switched,.pclk_stop_ok(stop_ok[p]),.pclk_wake_req(wake_req[p]),
            .rx_header(rx_header[2*S+:2*L]),.rx_data(corrected),
            .rx_k(rx_k[S*K+:L*K] | ((L*K)'(substitute)<<(EB_PIN*K))),
            .rx_status(port_status),.tx_data(data),.tx_k(keys),
            .tx_header(header),.tx_detect_rx(det),.tx_elec_idle(idle),
            .tx_data_valid(send),.tx_start_block(start),.power_down(power[p]),.rate(rate[p]),
            .m2p,.p2m,.state(state[p]),.gen(gen[p]),.link_width(width[p]),.link_up(link[p]),
            .in_l0(l0[p]),.dl_active(dl[p]),.d3hot(d3[p]),
            .csr_write(csr_write && p==0),.csr_addr,.csr_be(cfg_be),.csr_wdata,.csr_rdata(csr_rdata[p]),
            .req_valid(req_valid[p]),.req_op(req_op[p]),.req_addr(req_addr[p]),
            .req_target(cfg_target),.req_cookie(cookie[p]),.req_len(req_len[p]),
            .req_first_be(cfg_be),.req_last_be(req_len[p]==1 ? 4'h0 : 4'hf),.req_data(req_data[p]),
            .req_ready(req_ready[p]),.req_error(req_error[p]),.rsp_valid(rsp_valid[p]),
            .rsp_ready(rsp_ready[p]),.rsp_cookie(rsp_cookie[p]),.rsp_status(rsp_status[p]),
            .rsp_len(rsp_len[p]),.rsp_last(rsp_last[p]),.rsp_data(rsp_data[p]),
            .rsp_byte_count(rsp_bytes[p]),.rsp_lower(rsp_lower[p]),
            .mem_p_valid,.mem_p_ready,.mem_p_addr,.mem_p_len,.mem_p_first_be,.mem_p_last_be,.mem_p_data,
            .mem_np_valid,.mem_np_write,.mem_np_io,.mem_np_ready,.mem_np_addr,.mem_np_len,
            .mem_np_first_be,.mem_np_last_be,.mem_rsp_valid(response_offer),
            .mem_abort(p==0 && abort_host_response),.mem_rsp_ready,.mem_rdata,
            .irq_valid(irq && p==1),.irq_ready(irq_ready[p]),.root_irq(root_irq[p]),.turn_off(turn_off && p==0),
            .root_msi_write,.root_msi_address,.root_msi_data,
            .turn_off_ack(ack[p]),.bdf(bdf[p]),.bar0(bar0[p]),.errors(errors[p]));
        bit peer_idle, prior_control, saw_idle_margin;
        bit [1:0] last_retimers;
        localparam int MARGIN_PIN=p==0 ? CONNECTED-1 : EP_PIN;
        int sent_idle, detect_wait;
        always @(posedge pclk) begin
            // Include the Control SKP immediately before SDS in Recovery.Idle.
            if (DROP_MARGIN && stage==12 && dut.phy.os_valid[MARGIN_PIN]) begin
                if (dut.rx_margin_valid[MARGIN_PIN] &&
                    dut.rx_margin_cmd[15*MARGIN_PIN+:15]!=={8'h9c,7'h38})
                    $fatal(1,"p%0d stale Control SKP on upshift",p);
                prior_control<=dut.rx_margin_valid[MARGIN_PIN] && gen[p]==COMMON;
                if (gen[p]==COMMON && dut.phy.os_kind[4*MARGIN_PIN+:4]==OS_SDS)
                    saw_idle_margin<=prior_control;
            end
            if (!rst_n) last_retimers<=0;
            else if (state[p]==CFG_IDLE && gen[p]==1) last_retimers<=retimer_count;
            if (RETIMER_TEST && rst_n && (state[p]==DET_QUIET || state[p]==CFG_COMPLETE) &&
                dut.retimers!==last_retimers)
                $fatal(1,"p%0d changed Retimer status before negotiation",p);
            if (cycles>1 && !rst_n && term!=='0) $fatal(1,"p%0d reset termination",p);
            if (rst_n && (state[p]==DET_ACTIVE || state[p]==DISABLED || state[p]==L2_IDLE) && term!=='1)
                $fatal(1,"p%0d missing termination in state %0d",p,state[p]);
            if ((l0[p] || state[p]==L1_IDLE || state[p]==RC_LOCK) &&
                term!==(p==0 ? {L{1'b1}} : expected_lanes))
                $fatal(1,"p%0d termination %b active %b",p,term,expected_lanes);
            if (REJOIN && state[p]==CFG_COMPLETE && dut.phy.sent==OS_TS2 && dut.phy.rates[6]!==0)
                $fatal(1,"p%0d advertised width upconfiguration",p);
            if (state[p]==DET_WAIT) detect_wait++;
            else if (detect_wait!=0) begin
                if (state[p]!=DET_REPEAT || (1<<pclk_rate)!=SCALE || detect_wait!=762000*SCALE+1)
                    $fatal(1,"p%0d repeat Detect after %0d clocks at PCLK code %0d",p,detect_wait,pclk_rate);
                $display("PASS p%0d partial Detect: 12.192 ms at %0d kHz, %0d clocks until repeat",
                         p,62500<<pclk_rate,detect_wait);
                detect_wait=0;
            end
            if (l0[p]) begin peer_idle<=dut.got_eios; sent_idle<=0; end
            else if (dut.got_eios) peer_idle<=1;
            if (state[p]==PM_EIOS && dut.phy.finished && dut.phy.sent==OS_EIOS)
                sent_idle<=sent_idle+1;
            if (l0[p] && dut.enter_sleep && (dut.dl.frame.start || dut.dl.tx_grant))
                $fatal(1,"p%0d new packet on PM commit",p);
            if (dut.pm.request_in && p==0 && |dut.tx_ready)
                $fatal(1,"root accepted new TLP with PM request");
            if (state[p]==PM_EIOS && dut.dl.frame.busy)
                $fatal(1,"p%0d EIOS interrupted last DLLP",p);
            if (state[p]==PM_WAIT && (power[p]!=0 || !link[p] || !dl[p]))
                $fatal(1,"p%0d disabled RX before peer EIOS",p);
            if (power[p]==3 && !(&idle) && (p==0 || state[p]!=L2_WAKE || |det))
                $fatal(1,"unexpected Beacon from p%0d",p);
            if (state[p]==L2_WAKE && (power[p]!=3 || !link[p] || !dl[p] || stop_ok[p] ||
                    ~tx_idle[p]!=(PINS'(1)<<EP_ZERO) || dut.phy.tx_step))
                $fatal(1,"Beacon on wrong Lane or outside P2");
            if (stop_ok[p] && (state[p]!=L2_IDLE || power[p]!=3 || !dut.phy.pipe_ready))
                $fatal(1,"p%0d early PCLK removal",p);
            if ((state[p]==L1_ENTRY || state[p]==L2_IDLE) &&
                (!peer_idle || sent_idle!=(gen[p]==2 ? 2 : 1)))
                $fatal(1,"p%0d entered low power without EIOS exchange",p);
            if (root_msi_write) begin
                if (p!=0) $fatal(1,"Root Port MSI from Endpoint");
                if (HOST_ENUM) $display("RP_MSI %h %h",root_msi_address,root_msi_data);
                else if (MANAGE!=6 || root_msi_address!==64'h1_fee01000 || root_msi_data!==32'hcafe)
                    $fatal(1,"root vector delivery");
                root_vectors++;
            end
            if (p==0 && BOOT_SPEED!=0 && stage==0) begin
                if (state[p]==POLL_ACTIVE && dut.phy.rates[5:1]!=rate_mask(RP_MAX))
                    $fatal(1,"Polling did not advertise full capabilities");
                if (state[p]==CFG_COMPLETE && dut.phy.rates[5:1]!=rate_mask(BOOT_SPEED))
                    $fatal(1,"initial speed limit");
            end
            if (!rst_n) begin
                saw_control[p]<=0;
            end else if (dut.dl.tx_grant && dut.dl.send_control && !saw_control[p]) begin
                if (COMMON>=3 && gen[p]!=COMMON) $fatal(1,"DLLP before autonomous EQ completed");
                if (p==1 && COMMON>=3 && !saw_control[0]) $fatal(1,"EP sent first DLLP");
                saw_control[p]<=1;
            end
            // Match the lifetime of the PHY's per-link FOM counts after Beacon.
            if (!link[p]) eq_entries[p]=0;
            else if (state[p]==EQ1 && dut.phy.training.ticks==0 && dut.phy.training.prescale==0)
                eq_entries[p]++;
            if ((state[p]==EQ2 || state[p]==EQ3) &&
                dut.eq_status[4*(gen[p]-3)+:4]!==(state[p]==EQ2 ? 4'h2 : 4'h6))
                $fatal(1,"p%0d Gen%0d phase status %h",p,gen[p],dut.eq_status);
            if (l0[p]) begin
                if (gen[p]==5 && dut.tx_precode!==(p==0 ? EP_PRECODE : RP_PRECODE))
                    $fatal(1,"p%0d transmitter precoding",p);
                if (dut.phy.active!==expected_lanes || (idle & ~expected_lanes)!==~expected_lanes)
                    $fatal(1,"active lanes p%0d mask %b idle %b",p,dut.phy.active,tx_idle[p]);
                if ((62500<<pclk_rate)!=expected_khz(gen[p]) || dut.timer_pclk!=pclk_rate)
                    $fatal(1,"p%0d Gen%0d PCLK %0d kHz timer %0d kHz",p,gen[p],
                           62500<<pclk_rate,62500<<dut.timer_pclk);
                if (($time-last_edge)*expected_khz(gen[p])!=1_000_000_000)
                    $fatal(1,"p%0d Gen%0d PCLK period %0d ps",p,gen[p],$time-last_edge);
            end
            if (stage==23 && p==1 && dut.dl.accept[0] &&
                dut.dl.packets[7:0]==8'h33 && dut.dl.packets[63:56]==8'h19) received_off=1;
            if (stage==22) begin
                if (!l0[p] || !dl[p]) $fatal(1,"p%0d left L0 during writes",p);
                if (req_valid[p] && req_ready[p] && !first_cycle[p]) first_cycle[p]=cycles;
                if (mem_p_valid && mem_p_ready) begin
                    // One MSI arrived before the stream. Each DMA then
                    // brings the two counters level until its MSI arrives.
                    if (p==0 && is_msi!==(STREAM_MSI && delivered[p]==msi_seen))
                        $fatal(1,"out of order: %0d DMA, %0d MSI",delivered[p],msi_seen-1);
                    if (!is_msi) begin
                        if (mem_p_len!=PAYLOAD/4 || delivered[p]>=WRITE_COUNT ||
                            mem_p_addr!==write_target(R,delivered[p]) || mem_p_data!==write_data(R,delivered[p]))
                            $fatal(1,"p%0d write %0d order, address, length or data",p,delivered[p]);
                        delivered[p]++;
                    end
                    last_cycle[p]=cycles;
                end
            end
            if (!rst_n || (response_offer && mem_rsp_ready)) mem_rsp_valid<=0;
            if (p==0 && ((stage==35 && drained<8) || (stage==36 && drained<9)) && rsp_valid[p]!==1'b0)
                $fatal(1,"configuration response after %0d of nine Posted writes",drained);
            if (mem_p_valid && mem_p_ready) begin
                if (stage==36) begin
                    if (p!=0 || dl[p]!=(drained!=0) || !dut.old_post || mem_p_addr!==64'h42001800+4*drained ||
                        mem_p_len!=1 || mem_p_data[31:0]!==32'hdead8000+drained)
                        $fatal(1,"unexpected RP write after Link Disable");
                    drained++;
                end
                if (stage==34) begin
                    if (p!=0 || mem_p_len!=POLICY_DW || mem_p_addr!==64'h42001800 ||
                        mem_p_data[31:0]!==32'hfeed0000+window_writes)
                        $fatal(1,"changed RP write on reconfiguration");
                    window_writes++;
                end
                if (stage==21) begin
                    if (mem_p_len!=PAYLOAD/4) $fatal(1,"write was split at %0d DW",mem_p_len);
                    full_writes[p]++;
                end
                if (stage==24) begin
                    if (!mem_np_valid || doorbell[p] || mem_p_len!=1 || mem_np_len!=1 ||
                        mem_np_addr!==(p==0 ? 64'h42001000 : BASE+124) ||
                        mem_p_addr!==(p==0 ? 64'h42001300 : BASE+768) || mem_p_data[31:0]!==32'h12340000+R)
                        $fatal(1,"p%0d write failed to pass stalled read",p);
                    doorbell[p]<=1;
                end
                if (p==1 && (stage==14 || stage==15 || stage==17)) accepted_writes++;
                if (mem_p_first_be!=15 || mem_p_last_be!=(mem_p_len==1 ? 0 : 15)) $fatal(1,"write enables");
                if (is_msi) begin
                    if (mem_p_len!=1) $fatal(1,"bad MSI length");
                    if (HOST_ENUM) $display("MSI %h %h",mem_p_addr,mem_p_data[31:0]);
                    else if (mem_p_data[31:0]!==32'ha55a) $fatal(1,"bad MSI");
                    msi_seen++;
                end else for (int i=0;i<mem_p_len;i++) ram[mem_p_addr[11:2]+i]<=mem_p_data[i*32+:32];
            end
            if (mem_np_valid && mem_np_ready) begin
                if (p==0 && delay_host_response && mem_rsp_valid) $fatal(1,"RP overwrote pending host read");
                if (mem_np_write || mem_np_io || mem_np_first_be!=15 || mem_np_last_be!=(mem_np_len==1 ? 0 : 15))
                    $fatal(1,"read operation or enables");
                for (int i=0;i<mem_np_len;i++) mem_rdata[i*32+:32]<=ram[mem_np_addr[11:2]+i];
                mem_rsp_valid<=1;
            end
            if (stage==14 || stage==15 || stage==17) begin
                if (!dl[p] || !link[p] || (!l0[p] && stage!=17 && !rollover_seen))
                    $fatal(1,"unexpected link loss on wire error");
                if (stage==15 && p==0) begin
                    if (dut.dl.retry.fresh) original_seq<=dut.dl.seq;
                    if (dut.replay_rollover) begin
                        if (replays!=4 || !dut.outstanding) $fatal(1,"early retry rollover");
                        rollover_seen<=1;
                    end
                    if (state[p]==RC_LOCK) begin
                        if (!rollover_seen || !dut.outstanding || replays!=4)
                            $fatal(1,"retry queue lost during Recovery");
                        recovered<=1;
                    end
                end
                if (p==0 && dut.dl.retry.accepted && dut.dl.retry.replaying) begin
                    if (stage==15 && (!l0[p] || dut.dl.seq!==original_seq || (replays==4 && !recovered)))
                        $fatal(1,"retry order on rollover");
                    replays++;
                    last_progress=cycles;
                end
                if (p==1 && dut.dl.ack_grant && dut.dl.ack_dllp[7:0]==8'h10) naks++;
                if (p==1 && dut.dl.duplicate) duplicates++;
            end
            if (stage==42 && p==1 && dut.rx_tlp_valid[2] &&
                (!dut.tl.got_cpl || dut.rx_cpl_prior!==dut.dl.store.posted_level))
                $fatal(1,"Completion stalled or lost its Posted predecessors");
            if (stage==19 && (!dl[p] || !link[p])) $fatal(1,"lost DL during width recovery p%0d",p);
            // Occupancy and overflow are distinct. A full lane can
            // remain at capacity if no more data reach it before TS1.
            if (p==0 && LOSS_FULL>=0 && stage==19 && one_way_loss &&
                state[p]==RC_LOCK && width[p]==CONNECTED && gen[p]==COMMON)
                for (int i=0;i<L;i++)
                    if (HIGH_HALF[S+i] && dut.phy.receive_path.relative_space[7*i+:7]==0)
                        filled[i]<=1;
            // Allow one overflow on the expected pins (Base 5.0 section 4.2.4.8).
            if (p==0 && stage==19 && one_way_loss && dut.phy.receive_path.deskew_error) begin
                if (loss_reported || LOSS_OVERFLOW==0 || state[p]!=RC_LOCK || width[p]!=CONNECTED ||
                    dut.phy.receive_path.rx_valid!==HIGH_HALF[S+:L] ||
                    dut.phy.receive_path.deskew.pop!==1'b0 ||
                    dut.phy.receive_path.deskew.no_room!==L'(LOSS_OVERFLOW) ||
                    errors[p]!==1 || dut.phy.receive_path.lane_fault || dut.framing_error ||
                    dut.bad_tlp || dut.bad_dllp || dut.replay_timeout || dut.replay_rollover)
                    $fatal(1,"unexpected width recovery error on lanes %h",dut.phy.receive_path.deskew.no_room);
                loss_reported<=1;
            end else if (expect_frame) begin
                if (code_seen[p] || errors[p]!==1 || !dut.framing_error || dut.rx_error ||
                    |dut.framing_lane || dut.bad_dllp || dut.replay_timeout || dut.replay_rollover)
                    $fatal(1,"p%0d bad ordered decode error",p);
                code_seen[p]<=1;
                $display("p%0d RxStatus 100 lane %0d, deskewed to logical lane %0d",p,EB_PIN,BAD_LANE);
            end else if (eb_event && (inject || |errors[p])) begin
                if (EARLY_EB && inject && (l0!==2'b11 || dut.idle_sync[EB_PIN]!==1'b1))
                    $fatal(1,"p%0d expected synchronized electrical idle in L0",p);
                if (substitute) begin
                    if (errors[p]!==0 || dut.phy_lane_error!==(L'(1)<<EB_PIN))
                        $fatal(1,"p%0d early decode error or wrong physical lane",p);
                end else if (errors[p]!==1 || !dut.rx_error || dut.bad_tlp || dut.bad_dllp ||
                    dut.replay_timeout || dut.replay_rollover || dut.framing_error)
                    $fatal(1,"incorrect PIPE receiver error p%0d",p);
                if (inject) buffer_events[p]<=buffer_events[p]+1;
            end else if (stage==14 && p==1 && dut.bad_tlp && errors[p]==1) bad_packets++;
            else if (stage==15 && p==0 && dut.bad_dllp && errors[p]==1) bad_controls++;
            else if (stage==15 && p==0 && (dut.replay_timeout || dut.replay_rollover) && errors[p]==1) begin
                if (dut.replay_timeout) timeouts++;
            end
            else if (stage==17 && p==1 && errors[p]==1 &&
                     (COMMON<3 ? dut.dl.interrupted_tlp : dut.rx_error && dut.dl.receiving)) interruptions++;
            else if (rst_n && stage==13 && p==1 && dut.framing_error && errors[p]==1) frame_faults++;
            else if ((stage==20 || stage==34) && p==0 && errors[p]==4'ha && dut.tl.unsupported[0]) blocked_writes++;
            else if (rst_n && (|errors[p])) $fatal(1,
                "port%0d stage%0d cycle%0d errors=%b state=%0d bad_tlp/dllp/replay/protocol/flow/overflow/frame/rx=%b",
                p,stage,cycles,errors[p],state[p],{dut.bad_tlp,dut.bad_dllp,dut.replay_timeout,
                dut.protocol_error,dut.fc_error,dut.overflow,dut.framing_error,dut.rx_error});
        end
        if (MANAGE==17) for (genvar c=0;c<2;c++) begin : refresh
            // Count only valid, correctly scaled UpdateFCs at the far end.
            always @(posedge pclk)
                if (stage!=40 && stage!=41) updates[p][c]<=0;
                else updates[p][c]<=updates[p][c]+$countones(dut.dl.flow.received[c].good);
        end
        always @(state[p] or dl[p]) begin
            last_progress=cycles;
            if (TRACE) $display("cycle %0d p%0d state=%0d Gen%0d DL=%b PCLK=%0d kHz t=%0d ps",
                                cycles,p,state[p],gen[p],dl[p],62500<<pclk_rate,$time);
        end
    end
    task automatic check_root_irq(input bit msi);
        if (msi) expected_vectors++;
        if (root_irq[0]!==!msi || root_vectors!=expected_vectors)
            $fatal(1,"Root Port interrupt stage=%0d INTx=%b MSI=%0d/%0d",stage,root_irq[0],root_vectors,expected_vectors);
    endtask
    // Base 5.0 6.6.1 and Table 5-13. Keep both endpoints running for
    // every host wait cycle, including SKP and credit maintenance.
    task automatic host_delay(input int ms, input logic [5:0] expected_state, input bit run_timer=HOST_TIMING);
        int clocks;
        time started;
        logic [4:0] rate_code;
        if (run_timer) begin
            if (clk) @(negedge clk);
            started=$time;
            rate_code=port[0].pclk_rate;
            clocks=(62500*ms)<<rate_code;
            host_cycles+=clocks;
            repeat(clocks) begin
                @(negedge clk);
                if (!(&dl) || state[0]!=expected_state || state[1]!=expected_state ||
                    port[0].pclk_rate!=rate_code || port[1].pclk_rate!=rate_code)
                    $fatal(1,"link changed during %0d ms host wait",ms);
                last_progress=cycles;
            end
            if ($time-started!=ms*64'd1_000_000_000) $fatal(1,"host wait %0d ps",$time-started);
            $display("PASS host wait %0d ms in state %0d at %0d kHz, %0d clocks, %0d ps",
                     ms,expected_state,62500<<rate_code,clocks,$time-started);
        end
    endtask
    task automatic csr(input logic [11:0] addr, input logic [31:0] value);
        csr_write=1; csr_addr=addr; csr_wdata=value;
        @(negedge clk); csr_write=0;
    endtask
    task automatic issue(input int p, op, input logic [63:0] addr,
                         input int size, input logic [APP_W-1:0] data, input bit reject=0);
        req_op[p]=op; req_addr[p]=addr; req_data[p]=data; req_len[p]=size;
        if (op!=MWR) cookie[p]++;
        req_valid[p]=1;
        do @(posedge clk); while (!req_ready[p]);
        if (req_error[p]!==reject) $fatal(1,"op%0d address %h error=%b",op,addr,req_error[p]);
        @(negedge clk); req_valid[p]=0; last_progress=cycles;
    endtask
    task automatic write_stream(input int sender);
        for (int i=0;i<WRITE_COUNT;i++)
            issue(sender,MWR,write_target(sender,i),PAYLOAD/4,write_data(sender,i));
    endtask
    task automatic receive_data(input int p, words,input bit last,input logic [APP_W-1:0] data,
                                input int remaining=0, older=0);
        wait (rsp_valid[p]); repeat(2) @(negedge clk);
        if (remaining!=0 && (rsp_bytes[p]!==remaining[12:0] || rsp_lower[p]!==0))
            $fatal(1,"split completion p%0d byte count %0d lower %0d",p,rsp_bytes[p],rsp_lower[p]);
        if (rsp_status[p]!==0 || rsp_len[p]!==words || rsp_last[p]!==last ||
            rsp_cookie[p]!==cookie[p]-16'(older) || rsp_data[p]!==(data & ({APP_W{1'b1}}>>(APP_W-32*words))))
            $fatal(1,"stage%0d p%0d status %h words %0d last %b data %h expected %h",
                   stage,p,rsp_status[p],rsp_len[p],rsp_last[p],rsp_data[p],data);
        rsp_ready[p]=1; @(negedge clk); rsp_ready[p]=0; last_progress=cycles;
    endtask
    task automatic cfg(input bit wr,input logic [11:0] addr,input logic [31:0] data);
        issue(0,wr ? CFG_WR : CFG_RD,addr,1,data);
        receive_data(0,!wr,1,wr ? 0 : data);
    endtask
    // Base 5.0 section 4.2.13.3. Acknowledge each command before
    // changing the type or payload. No Command separates the steps.
    task automatic margin_pair(input logic [15:0] rp, ep, rp_status, ep_status);
        csr(RM,rp);
        cfg(1,EM,ep);
        repeat(MARGIN_DWELL ? expected_khz(COMMON)/100 : 44) @(negedge clk);
        cfg(0,EM,{ep_status,ep});
        if (RETIMER_TEST) while (csr_rdata[0]!=={rp_status,rp}) @(negedge clk);
        else if (csr_rdata[0]!=={rp_status,rp}) $fatal(1,"RP margin %h got %h",rp,csr_rdata[0]);
    endtask
    task automatic margin_idle;
        margin_pair(16'h9c38,16'h9c38,16'h9c38,16'h9c38);
    endtask
    task automatic sample_count;
        margin_pair(16'h8f09,16'h8f0e,16'h5109,16'h510e);
        margin_idle();
    endtask
    task automatic measure_step;
        // 160 million bits at either rate. The Table 8-11 sample
        // count is floor(3*log2(N)) = 81. Read it while sampling.
        if (MARGIN_DWELL) begin
            host_delay(COMMON==5 ? 5 : 10,L0,1);
            margin_idle();
            sample_count();
            margin_pair(16'h5510,16'h5510,RETIMER_TEST ? 16'h5514 : 16'h5511,16'h5516);
            margin_idle();
            margin_pair(16'h8f09,16'h8f0e,16'h5109,16'h510e);
            $display("PASS margin Gen%0d: %0d bits per PCLK, both sample counts 81 across error clear",COMMON,SAMPLED);
        end
    endtask
    task automatic finish_margin;
        margin_idle();
        margin_pair(16'h0f10,16'h0f10,RETIMER_TEST ? 16'h0f14 : 16'h0f11,16'h0f16);
        margin_idle();
        margin_pair(16'h5510,16'h5510,RETIMER_TEST ? 16'h5514 : 16'h5511,16'h5516);
        margin_idle();
        if (MARGIN_DWELL) sample_count();
    endtask
    task automatic rejected_read(input logic [63:0] addr);
        issue(1,MRD,addr,32,0);
        wait(rsp_valid[1]); @(negedge clk);
        if (rsp_status[1]!==UR || rsp_len[1]!==0 || rsp_bytes[1]!==128 ||
            rsp_cookie[1]!==cookie[1] || !rsp_last[1]) $fatal(1,"expected UR at %h",addr);
        rsp_ready[1]=1; @(negedge clk); rsp_ready[1]=0;
    endtask
    task automatic enumerate_ep;
        cfg(0,0,32'h00051234); cfg(0,4,32'h00100000);
        // Secondary reset and link disable reset EP configuration only.
        csr_addr=12'h00c; #1;
        if (csr_rdata[0]!==(stage==1 ? 32'h10000 : 32'h10010))
            $fatal(1,"RP header after reset %h",csr_rdata[0]);
        @(negedge clk);
        if (stage==1) csr(12'h00c,16);
        cfg(0,12'h00c,0); cfg(1,12'h00c,16); cfg(0,12'h00c,16);
        cfg(0,12'h010,12); cfg(0,12'h014,0);
        cfg(1,12'h010,'1); cfg(0,12'h010,32'hfffff00c);
        cfg(1,12'h010,BASE[31:0]); cfg(1,12'h014,BASE[63:32]); cfg(1,4,6);
        if (bar0[1]!==BASE || bdf[1]!==16'h0100) $fatal(1,"BAR or BDF");
        if (RETIMER_TEST) begin
            csr_addr=12'h090; #1;
            if (csr_rdata[0][23:22]!==retimer_count) $fatal(1,"RP Retimer status %h",csr_rdata[0]);
            @(negedge clk);
            issue(0,CFG_RD,12'h090,1,0);
            wait(rsp_valid[0]); @(negedge clk);
            if (rsp_status[0]!=0 || rsp_len[0]!=1 || rsp_data[0][23:22]!==retimer_count)
                $fatal(1,"EP Retimer status %h",rsp_data[0][31:0]);
            rsp_ready[0]=1; @(negedge clk); rsp_ready[0]=0;
            $display("PASS Retimer flags %b in both Link Status 2 registers",retimer_count);
        end
    endtask
    task automatic lane_hints;
        logic [31:0] expected;
        int rp;
        for (int i=0;i<RP_LANES;i+=2) begin
            expected=0;
            for (int j=0;j<2;j++) if (i+j<RP_LANES)
                expected[16*j+:16]={1'b0,HINTS[3*(i+j)+:3],4'd4,8'h04};
            csr_addr=12'h12c+2*i; #1;
            if (csr_rdata[0]!==expected) $fatal(1,"RP Gen3 hint %h expected %h",csr_rdata[0],expected);
        end
        @(negedge clk);
        for (int i=0;i<EP_LANES;i+=2) begin
            expected=0;
            for (int j=0;j<2;j++) if (i+j<EP_LANES) begin
                rp=REVERSE ? EP_LANES-1-i-j : i+j;
                expected[16*j+:16]=rp<CONNECTED && COMMON>=3 && (COMMON<5 || SEQUENTIAL) ?
                    {1'b0,HINTS[3*rp+:3],4'd4,8'd0} : 16'h7f00;
            end
            cfg(0,12'h12c+2*i,expected);
        end
    endtask
    task automatic check_ep_msi(input int count);
        irq=1; do @(posedge clk); while (!irq_ready[1]);
        @(negedge clk); irq=0; wait(msi_seen==count); @(negedge clk);
    endtask
    // The host enumerator addresses the RP on bus 0 through its CSR
    // port. All other accesses traverse the trained link as real TLPs.
    task automatic host_probe;
        logic [64:0] cmd;
        logic [11:0] addr;
        logic [31:0] value;
        bit writing;
        $display("HOST_SCAN");
        $fflush();
        // An all-zero record ends one scan. No transfer has zero byte enables.
        while ($fscanf(32'h80000000,"%h",cmd)==1 && cmd!=0) begin
            {writing,cfg_target,addr,cfg_be,value}=cmd;
            if (cfg_target==16'h0008) begin
                if (writing) csr(addr,value);
                else begin
                    csr_addr=addr; #1; value=csr_rdata[0]; @(negedge clk);
                end
            end else begin
                issue(0,writing ? CFG_WR : CFG_RD,addr,1,value);
                // Device 1..31 ends at the RP. Device 0 Function 7
                // travels on the Link and is rejected by the EP.
                if (rsp_valid[0]!== (|cfg_target[7:3])) $fatal(1,"routing %h",cfg_target);
                wait(rsp_valid[0]); @(negedge clk);
                value=rsp_data[0][31:0];
                if (cfg_target[7:0]!=0) begin
                    if (rsp_status[0]!==UR || rsp_cookie[0]!==cookie[0] || !rsp_last[0] ||
                        rsp_bytes[0]!==4 || rsp_len[0]!==0 || rsp_lower[0]!==0)
                        $fatal(1,"missing configuration UR %h",cfg_target);
                    rsp_ready[0]=1; @(negedge clk); rsp_ready[0]=0;
                end else receive_data(0,!writing,1,writing ? 0 : value,4);
            end
            $display("CFG %08h",value);
            $fflush();
        end
        cfg_be=15; cfg_target=16'h0100;
        if (bdf[1]!==cfg_target || bar0[1]!==BASE) $fatal(1,"host BDF or BAR assignment");
    endtask

    int last_reset_pair;
    always @(posedge clk)
        if (MANAGE==15 && state[1]==HOT_RESET && port[1].dut.phy.training.reset_pair)
            last_reset_pair<=cycles;

    task automatic start_ports;
        stage=0;
        repeat(4) @(negedge clk);
        if (bar0[1] || bdf[1] || |ack || |d3 || |rsp_valid || port[1].dut.tl.msi_enable)
            $fatal(1,"state retained across Fundamental Reset");
        rst_n=1; wake=1;
        repeat(5) @(negedge clk); wake=0;
        if (BOOT_SPEED!=0) csr(12'h090,BOOT_SPEED);
        if (SEQUENTIAL) csr(12'h1a8,1);
        if (EQ_CHANGE && !HOST_ENUM) csr(12'h124,2);
        if (MANAGE==22) begin
            // The first complete Polling.Configuration cycle accepts a
            // byte write without changing Target Link Speed (Base 5.0 4.2.6.2.3).
            wait(state[0]==POLL_CONFIG); @(negedge clk);
            expected_swing[0]=4;
            cfg_be=2; csr(12'h090,32'h200); cfg_be=15;
            if (state[0]!=POLL_CONFIG || csr_rdata[0][9:7]!==4 || port[0].dut.drive_margin ||
                csr_rdata[0][3:0]!==4'(BOOT_SPEED ? BOOT_SPEED : RP_MAX))
                $fatal(1,"RP TxMargin write during Polling.Configuration");
        end
        if (MANAGE==14 || MANAGE==15) begin
            // The software write precedes physical LinkUp by a few TS2s.
            wait(state[0]==CFG_COMPLETE); @(negedge clk);
            if (MANAGE==14) csr(12'h070,16);
            else csr(12'h03c,32'h00400000);
            wait(link[0]); @(negedge clk);
            while (link[0]) begin
                if (MANAGE==14 && (port[0].dut.dl.flow.state!==0 || port[0].dut.dl.flow.valid || port[0].dut.dl_up))
                    $fatal(1,"DL started with Link Disable set");
                if (gen[0]!=1 || gen[1]!=1 || port[0].dut.phy.rates[7])
                    $fatal(1,"autonomous speed change before disable or reset");
                @(negedge clk);
            end
            if (MANAGE==14) begin
                wait(state[0]==DISABLED && state[1]==DISABLED && &tx_idle[0] && &tx_idle[1]);
                repeat(16) @(negedge clk);
                csr(12'h070,0);
                wait(state[0]==DET_QUIET);
            end else begin
                int delay, minimum;
                wait(state[0]==HOT_RESET && state[1]==HOT_RESET);
                repeat(80) @(negedge clk);
                if (|link || port[0].dut.dl_up || port[1].dut.dl_up)
                    $fatal(1,"link active in Hot Reset");
                csr(12'h03c,0);
                // The RP may be polling before the EP's 2 ms timer expires.
                wait(state[0]==DET_QUIET);
                wait(state[1]==DET_QUIET); @(negedge clk);
                delay=cycles-1-last_reset_pair;
                minimum=125000<<port[1].pclk_rate;
                if (!last_reset_pair || delay<minimum || delay>minimum*3/2)
                    $fatal(1,"hot reset delay %0d clocks, minimum %0d",delay,minimum);
                $display("PASS hot reset: %0d clocks from the last TS1 pair",delay);
            end
            wake=1;
            repeat(12) @(negedge clk); wake=0;
        end
        wait (&dl && &l0 && gen[0]==COMMON && gen[1]==COMMON);
        @(negedge clk);
        host_delay(100,L0);
        if (width[0]!==CONNECTED || width[1]!==CONNECTED) $fatal(1,"width");
        if (MANAGE==14) $display("PASS late Link Disable: DL stayed inactive until restart, Gen%0d x%0d",COMMON,CONNECTED);
        if (MANAGE==15) $display("PASS hot reset before autonomous EQ, Gen%0d x%0d after restart",COMMON,CONNECTED);
        csr_addr=12'h070; #1;
        if (COMMON!=2 && csr_rdata[0][31:30]!=0) $fatal(1,"bandwidth event during initialization");
        @(negedge clk);
        if (COMMON>=3 && (!(&saw_control) || eq_entries[0]!=INITIAL_VISITS ||
            eq_entries[0]!=eq_entries[1])) $fatal(1,"initial EQ count %0d/%0d",eq_entries[0],eq_entries[1]);
        for (int i=0;i<3;i++) begin
            logic [3:0] expected;
            expected=i+3<=COMMON && (COMMON!=5 || SEQUENTIAL || i==2) ? 4'hf : 0;
            if (port[0].dut.eq_status[4*i+:4]!==expected || port[1].dut.eq_status[4*i+:4]!==expected)
                $fatal(1,"Gen%0d equalization completion status",i+3);
        end
        stage=1;
        if (MANAGE==18) begin
            int prior_eq;
            if (COMMON<3) $fatal(1,"MANAGE=18 requires a Gen3 or faster link");
            prior_eq=eq_entries[0];
            csr(12'h018,32'h00010100);
            cfg(1,12'h044,3);
            wait(state[0]==L1_IDLE && state[1]==L1_IDLE);
            @(negedge clk);
            csr(12'h124,1);
            csr(12'h070,32'h40000420);
            // Perform Equalization applies on L1 exit. The pending Retrain
            // Link still launches its own Recovery from the first L0.
            wait(l0[0]); @(negedge clk);
            if (csr_rdata[0][30] || !csr_rdata[0][27] || root_irq[0] || port[0].dut.force_eq ||
                eq_entries[0]!=prior_eq+1 || eq_entries[1]!=eq_entries[0])
                $fatal(1,"L1 exit EQ or retrain notification %h",csr_rdata[0]);
            wait(!l0[0]);
            wait(l0[0]); @(negedge clk);
            if (!csr_rdata[0][30] || csr_rdata[0][27] || !root_irq[0] ||
                eq_entries[0]!=prior_eq+1 || eq_entries[1]!=eq_entries[0] || !d3[1])
                $fatal(1,"directed equalization after L1 %h",csr_rdata[0]);
            csr(12'h070,32'h40000400);
            if (root_irq[0] || csr_rdata[0][30]) $fatal(1,"LBMS clear");
            // This time the EP wakes the link without an RP Retrain Link.
            wait(state[0]==L1_IDLE && state[1]==L1_IDLE); @(negedge clk);
            csr(12'h124,1);
            if (!csr_rdata[0][0] || state[0]!=L1_IDLE) $fatal(1,"L1 EQ command");
            restore_link=1; @(negedge clk); restore_link=0;
            wait(&l0); @(negedge clk);
            if (csr_rdata[0][0] || eq_entries[0]!=prior_eq+2 || eq_entries[1]!=eq_entries[0])
                $fatal(1,"EP wake did not consume Perform Equalization");
            csr_addr=12'h070; #1;
            if (|csr_rdata[0][31:30] || csr_rdata[0][27] || root_irq[0])
                $fatal(1,"unsolicited retrain or bandwidth event %h",csr_rdata[0]);
            cfg(1,12'h044,0);
            cfg(0,12'h044,8);
            $display("PASS Gen%0d x%0d RP and EP L1 wake, forced equalization, LBMS, INTx and D0",COMMON,CONNECTED);
            $finish;
        end
        if (HOST_ENUM) host_probe();
        else begin
            csr(12'h018,32'h00010100); csr(12'h024,32'h90019001);
            csr(12'h028,1); csr(12'h02c,1); csr(4,6);
            enumerate_ep();
        end
    endtask
    // Base 5.0 5.3.1. Keep watching through the RP's D0 delay to catch
    // requests that might otherwise escape when the link wakes.
    if (MANAGE==21) always @(posedge clk)
        if (stage==44 && (!(&dl) || |port[0].dut.tx_valid[1:0] || |port[1].dut.dl.accept))
            $fatal(1,"downstream traffic or link loss during RP power transition");
    task automatic bridge_ur(input logic [2:0] op, input logic [63:0] addr);
        issue(0,op,addr,1,0);
        if (!rsp_valid[0] || rsp_cookie[0]!==cookie[0] || rsp_status[0]!==UR ||
            rsp_len[0]!==0 || rsp_bytes[0]!==4 || !rsp_last[0] ||
            rsp_data[0]!==(op==CFG_RD ? 32'hffffffff : 0))
            $fatal(1,"missing local UR op%0d address %h",op,addr);
        rsp_ready[0]=1; @(negedge clk); rsp_ready[0]=0;
    endtask
    task automatic bridge_pm;
        csr(12'h018,32'h00020100);
        csr(12'h01c,32'h1010);
        csr(4,7);
        issue(0,MWR,BASE,1,32'h12345678);
        issue(0,MRD,BASE,1,0); receive_data(0,1,1,32'h12345678);
        cfg(1,12'h044,3);
        wait(state[0]==L1_IDLE && state[1]==L1_IDLE);
        host_delay(10,L1_IDLE);
        @(negedge clk);
        csr(12'h044,3);
        stage=44;
        host_delay(10,L1_IDLE);
        if (d3!==3 || csr_rdata[0]!==11) $fatal(1,"bridge D3hot");
        cfg_target=16'h0200;
        bridge_ur(CFG_RD,0);
        cfg_target=16'h0100;
        bridge_ur(CFG_WR,4);
        bridge_ur(MRD,BASE);
        bridge_ur(IO_RD,32'h1000);
        bridge_ur(IO_WR,32'h1000);
        issue(0,MWR,BASE,1,32'hdeadbeef,1);
        wait(state[0]==L1_IDLE && state[1]==L1_IDLE);
        @(negedge clk);
        csr(12'h044,0);
        host_delay(10,L1_IDLE);
        if (d3!==2 || csr_rdata[0]!==8 || rsp_valid[0]) $fatal(1,"bridge D0 or extra response");
        stage=1;
        cfg(1,12'h044,0);
        host_delay(10,L0);
        cfg(0,12'h044,8);
        cfg(0,4,32'h00100006);
        issue(0,MRD,BASE,1,0); receive_data(0,1,1,32'h12345678);
        issue(0,MWR,BASE,1,32'h87654321);
        issue(0,MRD,BASE,1,0); receive_data(0,1,1,32'h87654321);
        $display("PASS Gen%0d x%0d RP D3hot: local UR, posted reject, no downstream TLP, D0 configuration and BAR",COMMON,CONNECTED);
    endtask
    // Reuse Tags 0/1 while their earlier replies still wait for the
    // application. Only the second pair depends on both Posted writes.
    task automatic ordered_replies;
        localparam logic [63:0] A=64'h42001000;
        time began, checked, released;
        for (int i=0;i<4;i++) issue(1,MWR,A+128*i,1,32'h5a000000+i);
        wait(!port[1].dut.outstanding && !port[0].dut.outstanding);
        @(negedge clk); stage=42;
        for (int pair=0;pair<2;pair++) begin
            issue(0,MWR,BASE+640+4*pair,1,32'hfeedcafe+pair);
            wait(port[1].dut.dl.store.posted_level==pair+1);
            if (!pair) began=$time;
            @(negedge clk);
            for (int i=0;i<2;i++) begin
                issue(1,MRD,A+128*(2*pair+i),1,0);
                if (!port[1].dut.tl.requester.busy[i]) $fatal(1,"expected Tag %0d",i);
            end
            while (port[1].dut.transactions_pending) begin
                @(negedge clk);
                if ($time-began>=4us) $fatal(1,"late Completion for pair %0d",pair);
            end
            if (rsp_valid[1] || port[1].dut.tl.requester.queued!=2*(pair+1))
                $fatal(1,"response escaped before Posted write %0d",pair);
        end
        checked=$time-began;
        for (int pair=0;pair<2;pair++) begin
            stage=43;
            do @(posedge clk); while (!port[1].mem_p_ready);
            if (!port[1].mem_p_valid || rsp_valid[1] || !(&dl) || !(&l0))
                $fatal(1,"response passed Posted write %0d",pair);
            released=$time-began;
            @(negedge clk); stage=42;
            if (released>4us || port[1].ram[160+pair]!==32'hfeedcafe+pair || !rsp_valid[1])
                $fatal(1,"Posted write %0d or response release at %0d ps",pair,released);
            for (int i=0;i<2;i++)
                receive_data(1,1,1,32'h5a000000+2*pair+i,4,3-2*pair-i);
            if (rsp_valid[1]) $fatal(1,"extra response after pair %0d",pair);
        end
        $display("PASS Gen%0d x%0d W%0d: four Completions checked by %0d ps, Tags 0/1 reused, writes retired by %0d ps",
                 COMMON,CONNECTED,W,checked,released);
    endtask
    // A Posted write separates two parts of the same read (Table 2-40 D2a).
    // Keep the RP's second RAM result while a later DMA write changes that address.
    task automatic ordered_fragments(input bit wide);
        localparam logic [63:0] A=64'h42001000;
        logic [APP_W-1:0] data[3];
        time began, checked, released;
        cfg(1,12'h070,wide ? 8 : 0);
        if (port[0].dut.mps!==0 || port[1].dut.mps!==0 || port[1].dut.tl.mrrs==0 ||
            !port[0].dut.tl.rcb_128 || port[1].dut.tl.rcb_128!==wide)
            $fatal(1,"expected MPS 128, MRRS >=256 and EP RCB %0d",wide ? 128 : 64);
        for (int i=0;i<3;i++) data[i]=write_data(1,3*wide+i);
        for (int i=0;i<2;i++) issue(1,MWR,A+128*i,32,data[i]);
        do @(negedge clk); while (port[0].ram[32]!==data[1][31:0]);
        stage=42;
        for (int i=0;i<3;i++) begin
            issue(0,MWR,BASE+640+4*i,1,32'hfeed0000+4*wide+i);
            wait(port[1].dut.dl.store.posted_level==i+1);
            if (!i) began=$time;
            @(negedge clk);
            if (i==1) begin
                issue(1,MWR,A+128,32,data[2]);
                do @(negedge clk); while (port[0].ram[32]!==data[2][31:0]);
                if (!port[0].mem_rsp_valid || port[0].mem_rdata[1023:0]!==data[1][1023:0])
                    $fatal(1,"held host data changed during overwrite");
                delay_host_response=0;
            end else begin
                issue(1,MRD,i ? A+128 : A,i ? 32 : 64,0);
                if (port[1].dut.tl.requester.busy!==1 ||
                    port[1].dut.tl.requester.reserved!==((i ? 2 : 4)>>wide))
                    $fatal(1,"Tag 0 or RCB reservation at read %0d",i);
            end
            if (!i) begin
                // Gate only the second reply, before its RAM command handshakes.
                do @(negedge clk); while (!port[0].mem_np_valid || port[0].mem_np_addr!=A+128);
                delay_host_response=1;
                do @(negedge clk); while (!port[0].mem_rsp_valid || !port[1].dut.tl.requester.queued);
            end else while (port[1].dut.transactions_pending) @(negedge clk);
            if (rsp_valid[1] || port[1].dut.tl.requester.queued!==i+1 ||
                port[1].dut.transactions_pending!==(i==0))
                $fatal(1,"wrong read retirement behind write %0d",i);
        end
        checked=$time-began;
        for (int i=0;i<3;i++) begin
            stage=43;
            do @(posedge clk); while (!port[1].mem_p_ready);
            if (!port[1].mem_p_valid || port[1].mem_p_addr!==BASE+640+4*i ||
                rsp_valid[1] || !(&dl) || !(&l0)) $fatal(1,"response passed write %0d",i);
            released=$time-began;
            @(negedge clk); stage=42;
            if (released>4us || port[1].ram[160+i]!==32'hfeed0000+4*wide+i || !rsp_valid[1])
                $fatal(1,"write %0d or fragment release at %0d ps",i,released);
            receive_data(1,32,i!=0,data[i],i ? 128 : 256,i<2);
            if (rsp_valid[1]) $fatal(1,"extra fragment after write %0d",i);
        end
        $display("PASS Gen%0d x%0d W%0d EP RCB %0d: split read, Tag 0 reuse, old/new data, three replies by %0d ps, writes by %0d ps",
                 COMMON,CONNECTED,W,wide ? 128 : 64,checked,released);
    endtask
    // The application accepted a read on the old link. Its untagged reply
    // is still due after Secondary Bus Reset (Base 5.0 2.9.1, 7.5.1.3.13).
    time reset_pair_ps;
    if (MANAGE==23) always @(posedge port[1].pclk)
        if (state[1]==L0) reset_pair_ps<=0;
        else if (state[1]==HOT_RESET && port[1].dut.phy.training.reset_pair) reset_pair_ps<=$time;
    int host_completions;
    if (MANAGE==23) always @(posedge clk)
        if (port[0].dut.tx_valid[2] && port[0].dut.tx_ready[2]) begin
            if (delay_host_response) $fatal(1,"RP sent a Completion before the old reply arrived");
            host_completions++;
        end
    task automatic late_host_reply;
        localparam logic [63:0] A=64'h42001000;
        for (int trial=0;trial<2;trial++) begin
            stage=45;
            delay_host_response=1;
            issue(1,MWR,A,1,32'haaaa0000+trial);
            issue(1,MRD,A,1,0);
            wait(port[0].mem_rsp_valid); @(negedge clk);
            if (port[0].mem_rdata[31:0]!==32'haaaa0000+trial || !port[1].dut.transactions_pending)
                $fatal(1,"old read was not outstanding");
            csr(12'h03c,32'h00400000);
            wait(state[0]==HOT_RESET && state[1]==HOT_RESET);
            rate_recovery_cycles+=190000<<port[1].pclk_rate;
            repeat(62500<<port[0].pclk_rate) @(negedge clk);
            if (|link || |dl || bar0[1] || bdf[1] || port[1].dut.transactions_pending)
                $fatal(1,"EP did not reset");
            csr(12'h03c,0);
            last_progress=cycles;
            wait(state[1]==DET_QUIET);
            if (!reset_pair_ps || $time-reset_pair_ps<2ms || $time-reset_pair_ps>3ms)
                $fatal(1,"EP Hot Reset dwell %0d ps",$time-reset_pair_ps);
            // Let RP Polling wake the EP after Detect.Quiet.
            wait(&dl && &l0 && gen[0]==COMMON && gen[1]==COMMON);
            @(negedge clk);
            host_delay(100,L0);
            enumerate_ep();

            // The new read is queued at the RP. A later Posted write must
            // reach host RAM while the previous link's reply is withheld.
            issue(1,MWR,A,1,32'hbbbb0000+trial);
            issue(1,MRD,A,1,0);
            wait(port[0].dut.rx_tlp_valid[1]); @(negedge clk);
            issue(1,MWR,A+128,1,32'hfeed0000+trial);
            do @(negedge clk); while (port[0].ram[32]!==32'hfeed0000+trial);
            if (rsp_valid[1] || !port[0].mem_rsp_valid ||
                port[0].mem_rdata[31:0]!==32'haaaa0000+trial)
                $fatal(1,"RP lost the old reply or completed the new read early");
            abort_host_response=trial[0];
            delay_host_response=0;
            do @(posedge clk); while (!(port[0].response_offer && port[0].mem_rsp_ready));
            @(negedge clk); abort_host_response=0;
            receive_data(1,1,1,32'hbbbb0000+trial,4);
            csr_addr=12'h01c; @(negedge clk);
            if (csr_rdata[0][31:16]!==0 || host_completions!=trial+1 || rsp_valid[1])
                $fatal(1,"old response leaked: Secondary Status %h, completions %0d",
                       csr_rdata[0][31:16],host_completions);
        end
        $display("PASS Gen%0d x%0d: two hot resets, delayed host data and CA, Posted bypass, two fresh reads",
                 COMMON,CONNECTED);
    endtask
    initial begin
        logic [1023:0] pattern;
        for (int i=0;i<32;i++) pattern[32*i+:32]=32'h01020304+32'h01010101*i;
        start_ports();
        if (MANAGE==20) begin
            if (STRESS) begin ordered_fragments(0); ordered_fragments(1); end
            else ordered_replies();
            $finish;
        end
        if (MANAGE==21) begin bridge_pm(); $finish; end
        if (MANAGE==23) begin late_host_reply(); $finish; end
        if (CHECK_HINTS) lane_hints();
        if (COMMON==2) cfg(0,12'h090,32'h00010000 | EP_MAX);
        if (EQ_CHANGE) begin
            logic [11:0] eq_reg;
            logic [31:0] complete, request_bit;
            eq_reg=COMMON==3 ? 12'h090 : COMMON==4 ? 12'h16c : 12'h1ac;
            // Enhanced Link Behavior records the partner's TS2 offer.
            // Sequential training disables the RP's Gen5 shortcut.
            complete=COMMON==3 ? (32'h001e0000 | EP_MAX) : COMMON==4 ? 32'h0f :
                     {22'd0,EP_PRECODE,RP_PRECODE,1'b0,!SEQUENTIAL,2'b0,4'hf};
            request_bit=COMMON==3 ? 32'h00200000 : 32'h10;
            // The host must finish programming both MSI targets first.
            if (HOST_ENUM) begin csr(12'h124,2); @(negedge clk); end
            check_root_irq(HOST_ENUM);
            csr_addr=eq_reg;
            #1;
            if (!csr_rdata[0][COMMON==3 ? 21 : 4])
                $fatal(1,"missing equalization request COMMON%0d status=%h",COMMON,csr_rdata[0]);
            cfg(0,eq_reg,complete | request_bit);
            if (EQ_REPAIR) begin
                int old_count;
                old_count=eq_entries[0];
                if (RETRY_EQ) begin
                    csr(12'h070,32);
                    wait(!l0[0]); wait(&l0); @(negedge clk);
                    csr_addr=eq_reg; #1;
                    if (eq_entries[0]!=old_count || eq_entries[1]!=old_count || root_irq[0]!==!HOST_ENUM ||
                        !csr_rdata[0][COMMON==3 ? 21 : 4])
                        $fatal(1,"plain Retrain changed pending EQ or repeated evaluation");
                end
                csr(12'h124,3); csr(12'h070,32);
                wait(!l0[0]); wait(&l0); repeat(2) @(negedge clk);
                csr_addr=12'h124; #1;
                if (csr_rdata[0]!=2 || eq_entries[0]!=old_count+1 || eq_entries[1]!=eq_entries[0])
                    $fatal(1,"EQ redo count or command");
                cfg(0,eq_reg,complete);
                if (RETRY_EQ) $display("PASS Gen%0d x%0d: kept P5/P6 on Retrain, repeated EQ from P4",COMMON,CONNECTED);
            end else csr(eq_reg,request_bit);
            if (root_irq[0]) $fatal(1,"equalization interrupt remained");
        end
        stage=2;
        issue(0,MWR,BASE+124,32,pattern);
        issue(0,MRD,BASE+124,32,0);
        receive_data(0,1,0,pattern[31:0]); receive_data(0,31,1,pattern>>32);
        stage=3;
        issue(1,MWR,64'h42001000,32,~pattern);
        issue(1,MRD,64'h42001000,32,0); receive_data(1,32,1,~pattern);
        if (POSTED_BYPASS) begin
            stage=24;
            // One read stalls in the completer and eight more fill its
            // NP queue. Plenty of Tags remain, but neither side has NPH.
            for (int i=0;i<9;i++) begin
                fork
                    issue(0,MRD,BASE+124,1,0);
                    issue(1,MRD,64'h42001000,1,0);
                join
            end
            wait(port[0].dut.dl.store.queue[1].count==8 && port[1].dut.dl.store.queue[1].count==8);
            @(negedge clk);
            // Repeat the EP read and offer an RP configuration write.
            // Neither has been accepted when the two doorbells arrive.
            req_op[0]=CFG_WR; req_addr[0]=4; req_data[0]=6;
            cookie[0]++; cookie[1]++; req_valid=3;
            repeat(5) begin
                @(posedge clk);
                if (|req_ready || |req_error || !port[0].dut.tx_valid[1] || !port[1].dut.tx_valid[1])
                    $fatal(1,"expected two NP requests awaiting credit");
            end
            @(negedge clk);
            fork
                issue(0,MWR,BASE+768,1,32'h12340000);
                issue(1,MWR,64'h42001300,1,32'h12340001);
            join
            wait(&doorbell); @(negedge clk); stage=3;
            // issue() increments each Cookie. Restore both withheld IDs.
            cookie[0]--; cookie[1]--;
            fork
                issue(0,CFG_WR,4,1,6);
                issue(1,MRD,64'h42001000,1,0);
            join
            for (int i=9;i>0;i--) begin
                receive_data(0,1,1,pattern[31:0],0,i);
                receive_data(1,1,1,~pattern[31:0],0,i);
            end
            receive_data(0,0,1,0);
            receive_data(1,1,1,~pattern[31:0]);
            if (|rsp_valid || port[0].dut.transactions_pending || port[1].dut.transactions_pending ||
                port[0].dut.tl.requester.reserved!=0 || port[1].dut.tl.requester.reserved!=0)
                $fatal(1,"unretired request or response after Posted bypass");
            $display("PASS both directions: Posted writes bypassed a read and a write with NPH exhausted");
        end
        if (WINDOW_GUARD) begin
            stage=20;
            // Both addresses index the same modeled RAM word. A reflected
            // write reaching host memory would destroy the original data.
            issue(1,MWR,BASE,32,pattern);
            rejected_read(BASE);
            csr_addr=12'h068; #1;
            if (blocked_writes!=1 || csr_rdata[0][19:16]!==4'ha) $fatal(1,"posted UR status");
            @(negedge clk); csr(12'h068,{16'ha,csr_rdata[0][15:0]});
            csr(4,2); rejected_read(64'h42001000);
            csr(4,6);
            issue(1,MRD,64'h42001000,32,0); receive_data(1,32,1,~pattern);
            // The RP host changes its own configuration while the application
            // stalls. Each write keeps the policy in effect upon arrival.
            if (PAYLOAD>128) begin
                csr(12'h068,32'h2830);
                cfg(1,12'h068,32'h2830);
            end
            stage=33;
            for (int i=0;i<2;i++) issue(1,MWR,64'h42001800,POLICY_DW,32'hfeed0000+i);
            wait(port[0].dut.dl.store.posted_level==2 && !port[1].dut.outstanding);
            @(negedge clk);
            csr(4,2);
            if (!port[0].mem_p_valid) $fatal(1,"BME changed the blocked write");
            issue(1,MWR,64'h42001800,1,32'hbad00002);
            wait(port[0].dut.dl.store.posted_level==3);
            @(negedge clk); csr(4,6);
            csr(12'h020,32'h42004200);
            issue(1,MWR,64'h42001800,1,32'hbad00003);
            wait(port[0].dut.dl.store.posted_level==4);
            @(negedge clk); csr(12'h020,32'h0000fff0);
            issue(1,MWR,64'h42001800,POLICY_DW,32'hfeed0002);
            wait(port[0].dut.dl.store.posted_level==5);
            @(negedge clk);
            if (PAYLOAD>128) csr(12'h068,32'h2810);
            csr(12'h044,3);
            if (!port[0].mem_p_valid) $fatal(1,"D3hot changed the blocked write");
            stage=34;
            wait(port[0].dut.dl.store.posted_level==0);
            @(negedge clk);
            if (window_writes!=3 || blocked_writes!=3) $fatal(1,"RP accepted or blocked the wrong writes");
            stage=3;
            csr(12'h044,0);
            if (PAYLOAD>128) cfg(1,12'h068,32'h2810);
            csr_addr=12'h068; @(negedge clk);
            csr(12'h068,{16'ha,csr_rdata[0][15:0]});
            issue(1,MRD,64'h42001800,1,0); receive_data(1,1,1,32'hfeed0002);
            $display("PASS Root Port: %0d DW writes across BME, window, MPS and D3hot changes",POLICY_DW);
        end
        if (!HOST_ENUM) begin
            cfg(1,12'h054,EP_MSI[31:0]); cfg(1,12'h058,EP_MSI[63:32]);
            cfg(1,12'h05c,32'ha55a); cfg(1,12'h050,32'h10000);
        end
        check_ep_msi(1);
        stage=4;
        if (COMMON>=4) begin
            logic [15:0] speed;
            // Base 5.0 section 4.2.13.3. Use active physical lanes and
            // suspend autonomous speed changes during measurement.
            csr_addr=12'h090; #1; speed=csr_rdata[0][15:0]; @(negedge clk);
            csr(12'h090,speed|32); cfg(1,12'h090,EP_MAX|32);
            margin_idle();
            margin_pair(16'h8809,16'h880e,16'h1709,COMMON==5 ? 16'h170e : 16'h140e);
            margin_idle();
            margin_pair(16'h8909,16'h8a0e,COMMON==5 ? 16'h7f09 : 16'h2009,COMMON==5 ? 16'h3f0e : 16'h080e);
            margin_idle();
            margin_pair(16'h8c09,16'h8b0e,COMMON==5 ? 16'h2d09 : 16'h0509,COMMON==5 ? 16'h320e : 16'h190e);
            margin_idle();
            margin_pair(16'h0521,16'h061e,16'h8021,16'h801e);
            measure_step();
            margin_idle();
            margin_pair(COMMON==5 ? 16'h7f21 : 16'h2021,COMMON==5 ? 16'h3f1e : 16'h081e,
                        16'h8021,16'h801e);
            measure_step();
            finish_margin();
            margin_pair(16'h8421,16'h481e,16'h8021,16'h801e);
            measure_step();
            finish_margin();
            cfg(1,12'h090,EP_MAX); csr(12'h090,speed);
        end
        if (PAYLOAD>128) begin
            logic [APP_W-1:0] contents;
            stage=21;
            csr(12'h068,32'h5810 | (MPS_CODE<<5));
            cfg(1,12'h068,32'h5810 | (MPS_CODE<<5));
            for (int i=0;i<PAYLOAD/4;i++) contents[32*i+:32]=32'h51aa0000+i;
            // Opposite directions use 4-DW and 3-DW headers respectively.
            fork
                issue(0,MWR,BASE,PAYLOAD/4,contents);
                issue(1,MWR,64'h42001000,PAYLOAD/4,~contents);
            join
            fork
                issue(0,MRD,BASE,PAYLOAD/4,0);
                issue(1,MRD,64'h42001000,PAYLOAD/4,0);
            join
            fork
                receive_data(0,PAYLOAD/4,1,contents,PAYLOAD);
                receive_data(1,PAYLOAD/4,1,~contents,PAYLOAD);
            join
            if (full_writes[0]!=1 || full_writes[1]!=1) $fatal(1,"write count");
            $display("PASS MPS %0d B: one write and one Completion per direction",PAYLOAD);
            stage=4;
        end
        if (WRITE_COUNT>0) begin
            // Both sources offer writes continuously. Count through
            // acceptance of the last write at the remote memory port.
            wait(!port[0].dut.outstanding && !port[1].dut.outstanding);
            repeat(8) @(negedge clk);
            stage=22;
            fork
                write_stream(0);
                write_stream(1);
                if (STREAM_MSI) begin
                    irq=1;
                    repeat (WRITE_COUNT) begin
                        do @(posedge clk); while (!irq_ready[1]);
                        @(negedge clk);
                    end
                    irq=0;
                end
            join
            wait(delivered[0]==WRITE_COUNT && delivered[1]==WRITE_COUNT && msi_seen==EXPECTED_MSI);
            // A cumulative ACK can precede the remote memory commit.
            do @(negedge clk); while (port[0].dut.outstanding || port[1].dut.outstanding ||
                port[0].dut.rx_tlp_valid[0] || port[1].dut.rx_tlp_valid[0] ||
                port[0].mem_p_valid || port[1].mem_p_valid);
            if (STREAM_MSI) $display("PASS interleaved %0d EP DMA writes and %0d MSI",WRITE_COUNT,msi_seen-1);
            $display("PASS posted traffic: Gen%0d x%0d W%0d PCLK %0d kHz, %0d bytes each, RP->EP %0d periods, EP->RP %0d periods",
                     gen[0],width[0],W,62500<<port[0].pclk_rate,PAYLOAD*WRITE_COUNT,
                     last_cycle[1]-first_cycle[0],last_cycle[0]-first_cycle[1]);
            stage=4;
        end
        if (STRESS) begin
            for (int i=0;i<32;i++) issue(0,MWR,BASE+i*128,32,pattern+i);
            for (int i=0;i<32;i++) begin
                issue(0,MRD,BASE+i*128,32,0);
                receive_data(0,32,1,pattern+i);
            end
            // Raise MRRS to 4096 B while leaving MPS at 128 B.
            csr(12'h068,32'h5810); cfg(1,12'h068,32'h5810);
            issue(0,MRD,BASE,1024,0);
            for (int i=0;i<32;i++) receive_data(0,32,i==31,pattern+i,4096-i*128);
            for (int i=0;i<32;i++) issue(1,MWR,64'h42001000+i*128,32,(~pattern)+i);
            // This RP advertises a fixed 128-byte RCB. Two complete
            // pages must fit before the application consumes any data.
            csr_addr=12'h070; #1;
            if (!csr_rdata[0][3]) $fatal(1,"Root RCB");
            @(negedge clk);
            cfg(1,12'h070,8);
            repeat(2) issue(1,MRD,64'h42001000,1024,0);
            cfg(1,12'h070,0);
            for (int n=1;n>=0;n--)
                for (int i=0;i<32;i++) receive_data(1,32,i==31,(~pattern)+i,4096-i*128,n);
            $display("PASS RCB 128 B: two concurrent EP 4 KiB reads, 64 verified fragments");
        end
        if (FAULT) begin
            int pins, expected, first_pin;
            stage=13; expected=0; first_pin=REVERSE ? EP_LANES-1-BAD_LANE : BAD_LANE;
            for (int pass=0;pass<(CONNECTED>=4 ? 2 : 1);pass++) begin
                wait(!port[0].dut.outstanding && !port[1].dut.outstanding);
                repeat(32) @(negedge clk);
                while (!port[0].dut.tx_take || |port[0].dut.data_in) @(negedge clk);
                pins=pass==0 ? 1<<BAD_LANE : 10<<(CONNECTED-4);
                for (int i=0;i<CONNECTED;i++) if (pins[i]) begin
                    inject_idle[i*W]=1;
                    expected[REVERSE ? EP_LANES-1-i : i]=1;
                end
                @(negedge clk); inject_idle=0;
                wait(!l0[1]); wait(&l0); repeat(4) @(negedge clk);
                if (frame_faults!=pass+1 || !(&dl)) $fatal(1,"framing error recovery");
                cfg(0,12'h128,expected);
            end
            cfg(1,12'h128,1<<first_pin);
            cfg(0,12'h128,expected & ~(1<<first_pin));
            $display("PASS framing diagnostics: EP pins %h, independent RW1C",expected);
            cfg(1,12'h128,'1); cfg(0,12'h128,0);
            // Recovery.Idle sends Control SKP before SDS at Gen4+.
            // One flipped wire bit affects two parity inputs with precoding.
            if (COMMON>=4) for (int i=0;i<3;i++) begin
                cfg(0,12'h170+4*i,COMMON==5 && EP_PRECODE ? 0 : expected);
                cfg(1,12'h170+4*i,'1); cfg(0,12'h170+4*i,0);
            end
            issue(0,MWR,BASE+64,4,pattern); issue(0,MRD,BASE+64,4,0);
            receive_data(0,4,1,pattern[127:0]);
        end
        if (WIRE_ERRORS) begin
            wait(!port[0].dut.outstanding && !port[1].dut.outstanding);
            repeat(32) @(negedge clk);
            for (int pass=0;pass<2;pass++) begin
                stage=14+pass;
                issue(0,MWR,BASE+1024,32,pattern+pass);
                wait(!port[0].dut.outstanding); repeat(8) @(negedge clk);
                if (bad_packets!=1 || naks!=1 || bad_controls!=4*pass || timeouts!=4*pass ||
                    replays!=4*pass+1 || duplicates!=4*pass || accepted_writes!=pass+1 || recovered!=(pass==1))
                    $fatal(1,"pass%0d bad=%0d/%0d NAK=%0d timeout=%0d replays=%0d duplicates=%0d writes=%0d",
                        pass,bad_packets,bad_controls,naks,timeouts,replays,duplicates,accepted_writes);
                stage=16;
                issue(0,MRD,BASE+1024,32,0);
                receive_data(0,32,1,pattern+pass);
                wait(!port[1].dut.outstanding); repeat(8) @(negedge clk);
            end
            if (COMMON>=3) begin
                // A flipped pre-coded bit changes two data bits before
                // parity is computed. At the other rates it changes one.
                logic [11:0] status_addr;
                logic [31:0] ep_mask, rp_mask;
                status_addr=COMMON==3 ? 12'h128 : 12'h170;
                ep_mask=COMMON==5 && EP_PRECODE ? 0 : 1<<(REVERSE ? EP_LANES-1 : 0);
                rp_mask=COMMON==5 && RP_PRECODE ? 0 : 1<<(4%CONNECTED);
                cfg(0,status_addr,ep_mask);
                csr_addr=status_addr; #1;
                if (csr_rdata[0]!==rp_mask) $fatal(1,"RP parity %h expected %h",csr_rdata[0],rp_mask);
                @(negedge clk);
                if (COMMON>=4) begin
                    cfg(0,12'h174,ep_mask);
                    cfg(0,12'h178,ep_mask);
                end
                if (CONNECTED<=4) cfg(1,12'h128,'1);
            end
            if (COMMON<3 || CONNECTED<=4) begin
                wait(!port[0].dut.outstanding && !port[1].dut.outstanding);
                repeat(8) @(negedge clk);
                stage=17;
                issue(0,MWR,BASE+1024,32,~pattern);
                wait(!l0[1]); wait(&l0 && !port[0].dut.outstanding); repeat(8) @(negedge clk);
                if (interruptions!=1 || naks!=2 || replays!=6 || accepted_writes!=3)
                    $fatal(1,"interrupted TLP events %0d/%0d/%0d/%0d",interruptions,naks,replays,accepted_writes);
                stage=16;
                if (COMMON>=3) cfg(0,12'h128,1<<(REVERSE ? EP_LANES-1-BAD_LANE : BAD_LANE));
                issue(0,MRD,BASE+1024,32,0);
                receive_data(0,32,1,~pattern);
            end
            $display("PASS PIPE errors: TLP corruption, NAK, four ACK losses, retry rollover, Recovery, exact write count");
        end
        if (LANE_LOSS) begin
            stage=19;
            issue(0,MWR,BASE+64,4,~pattern);
            wait(!port[0].dut.outstanding && !port[1].dut.outstanding);
            if (LOSS_WAIT==0 && clk) @(negedge clk);
            repeat(LOSS_WAIT) @(negedge clk);
            csr(12'h070,32'hc0000400);
            // Erase only the lower half of the Endpoint-to-Root wires.
            // The peer still receives all lanes until the change is negotiated.
            // A fast link can spend one 24 ms receiver-lock timeout
            // at its original clock before returning to Gen1.
            if (COMMON>1) rate_recovery_cycles=1550000<<port[0].pclk_rate;
            one_way_loss=1;
            wait(!l0[0]);
            wait(&l0 && width[0]==CONNECTED/2 && width[1]==CONNECTED/2);
            repeat(4) @(negedge clk);
            check_root_irq(HOST_ENUM);
            if (csr_rdata[0][31:30]!==1 || csr_rdata[0][25:20]!=CONNECTED/2)
                $fatal(1,"width management %h",csr_rdata[0]);
            csr(12'h070,32'h40000000);
            if (root_irq[0]) $fatal(1,"width IRQ clear");
            if (LOSS_FULL>=0) begin
                if (int'(filled)!==LOSS_FULL) $fatal(1,"full lanes %h expected %h",filled,LOSS_FULL);
                $display("PASS one-way loss: full lanes %h at wait %0d",filled,LOSS_WAIT);
            end
            if (LOSS_OVERFLOW!=0) begin
                if (!loss_reported) $fatal(1,"missing deskew overflow");
                csr_addr=12'h068; #1;
                if (!csr_rdata[0][16]) $fatal(1,"deskew error missing from Device Status");
                csr(12'h068,{16'd1,csr_rdata[0][15:0]});
                if (csr_rdata[0][16]) $fatal(1,"deskew error clear");
                $display("PASS one-way loss: deskew overflow %h reported and cleared",16'(LOSS_OVERFLOW));
            end
            if (COMMON>1) begin
                if (gen[0]!=1 || gen[1]!=1) $fatal(1,"expected Gen1 width repair");
                // Re-arm the same source for a directed speed change.
                csr(12'h070,32'h420);
                wait(&l0 && gen[0]==COMMON && gen[1]==COMMON);
                repeat(4) @(negedge clk);
                check_root_irq(HOST_ENUM);
                if (width[0]!=CONNECTED/2 || width[1]!=CONNECTED/2 || csr_rdata[0][31:30]!==1)
                    $fatal(1,"width or status lost when restoring speed");
                csr(12'h070,32'h40000000);
            end
            if (REJOIN) begin
                // Neither side advertised width upconfiguration. Reconnect
                // the wires before a software Retrain, with LinkUp retained.
                one_way_loss=0;
                repeat(32) @(negedge clk);
                csr_addr=12'h070; #1;
                if (csr_rdata[0][31:30]!==0 || root_irq[0] || root_vectors!=expected_vectors)
                    $fatal(1,"stale bandwidth status");
                csr(12'h070,32'h420);
                wait(!l0[0]); wait(&l0); repeat(4) @(negedge clk);
                check_root_irq(HOST_ENUM);
                if (gen[0]!=COMMON || gen[1]!=COMMON || width[0]!=CONNECTED/2 || width[1]!=CONNECTED/2 ||
                    csr_rdata[0][31:30]!==1 || csr_rdata[0][25:20]!=CONNECTED/2)
                    $fatal(1,"unadvertised width change after Retrain %h",csr_rdata[0]);
                csr(12'h070,32'h40000400);
                if (csr_rdata[0][31:30]!==0 || root_irq[0]) $fatal(1,"Retrain IRQ clear");
                $display("PASS wires restored before Retrain: held Gen%0d x%0d with DL active",COMMON,width[0]);
            end
            cfg(0,12'h010,BASE[31:0] | 12);
            issue(0,MRD,BASE+64,4,0); receive_data(0,4,1,{~pattern[127:0]});
            issue(1,MWR,64'h42001000,32,pattern);
            issue(1,MRD,64'h42001000,32,0); receive_data(1,32,1,pattern[1023:0]);
            $display("PASS unidirectional lane loss: DL retained, Gen%0d x%0d, data preserved",gen[0],width[0]);
        end
        if (HOST_ENUM && (MANAGE==5 || MANAGE==8 || MANAGE==9)) csr(12'h050,0);
        if (MANAGE==17) begin
            // One millisecond spans 33 or 34 ordinary refreshes per pool,
            // and 8 or 9 with Extended Synch. Neither may cause Recovery.
            for (int ext=0;ext<2;ext++) begin
                int minimum;
                minimum=ext ? 8 : 33;
                cfg(1,12'h070,ext<<7); csr(12'h070,ext<<7);
                wait(!port[0].dut.outstanding && !port[1].dut.outstanding);
                repeat(64) @(negedge clk);
                stage=40+ext;
                host_delay(1,L0,1);
                for (int i=0;i<2;i++) for (int c=0;c<2;c++)
                    if (updates[i][c]<minimum || updates[i][c]>minimum+1)
                        $fatal(1,"p%0d pool%0d Extended Synch=%0d refreshes=%0d",i,c,ext,updates[i][c]);
                $display("PASS UpdateFC per ms Extended Synch=%0d RP %0d/%0d EP %0d/%0d",ext,
                    updates[0][0],updates[0][1],updates[1][0],updates[1][1]);
                stage=4;
            end
            cfg(1,12'h070,0); csr(12'h070,0);
        end else if (MANAGE==16) begin
            wait(!port[0].dut.outstanding && !port[1].dut.outstanding);
            for (int k=0;k<3;k++) for (int p=0;p<2;p++) begin
                repeat(32) @(negedge clk);
                stage=38+p;
                buffer_code=k==0 ? 5 : k==1 ? 6 : 4;
                // PIPE 5.1 9.4. Let the early carrier indication traverse
                // both synchronizer stages before a valid buffered symbol.
                if (EARLY_EB) begin
                    early_buffer[p]=1;
                    repeat(2) @(negedge clk);
                end
                inject_buffer[p]=1;
                wait(buffer_events[p]==k+1); @(negedge clk);
                inject_buffer[p]=0;
                early_buffer[p]=0;
                wait(!l0[p]); wait(&l0);
                repeat(16) @(negedge clk);
                if (!(&dl) || gen[p]!=COMMON || width[p]!=CONNECTED ||
                    (k==2 && COMMON<3 && !code_seen[p]) || buffer_resets[p]!=(k==0 ? 1 : 2))
                    $fatal(1,"p%0d RxStatus %b resets %0d",p,buffer_code,buffer_resets[p]);
            end
            stage=4;
            issue(0,MWR,BASE+512,32,pattern);
            issue(0,MRD,BASE+512,32,0); receive_data(0,32,1,pattern);
            issue(1,MWR,64'h42001200,32,~pattern);
            issue(1,MRD,64'h42001200,32,0); receive_data(1,32,1,~pattern);
            $display("PASS PIPE buffer resets: overflow, underflow, decode-only, Recovery and bidirectional data");
        end else if (MANAGE==13) begin
            // Both ports have acknowledged all writes. Only the RP keeps
            // its accepted upstream traffic across Link Disable.
            stage=35;
            for (int i=0;i<8;i++) begin
                issue(1,MWR,64'h42001800+4*i,1,32'hdead8000+i);
                issue(0,MWR,BASE+2048+4*i,1,32'hcafe0800+i);
            end
            wait(port[0].dut.dl.store.posted_level==8 && port[1].dut.dl.store.posted_level==8 &&
                 !port[0].dut.outstanding && !port[1].dut.outstanding);
            @(negedge clk);
            for (int pass=0;pass<2;pass++) begin
                csr(12'h070,16);
                wait(state[0]==DISABLED && state[1]==DISABLED);
                wait(&tx_idle[0] && &tx_idle[1]);
                repeat(16) @(negedge clk);
                if (!port[0].mem_p_valid || port[1].mem_p_valid || |dl ||
                    port[0].dut.dl.store.posted_level!=8+pass || port[1].dut.dl.store.posted_level!=0)
                    $fatal(1,"posted queues on link loss %0d",pass);
                if (pass && port[0].dut.tl.requester.queued!=2)
                    $fatal(1,"lost validated configuration responses on DL_Down");
                csr(4,2);
                csr(12'h070,0);
                if (pass) begin
                    // Keep backpressure beyond the entire InitFC1 deadline.
                    repeat(2500<<port[0].pclk_rate) begin
                        @(negedge clk);
                        last_progress=cycles;
                        if (state[0]!=DISABLED || |link) $fatal(1,"full RP left Disabled");
                    end
                    if (csr_rdata[0][4]!==0 || !port[0].dut.dl.posted_full)
                        $fatal(1,"Link Disable readback or queue depth");
                    stage=36;
                    wait(drained==1); @(negedge clk); stage=35;
                end
                if (pass) begin
                    time started;
                    int cls;
                    wait(port[0].dut.dl.flow.state==2);
                    started=$time;
                    cls=0;
                    while (cls<3) begin
                        @(posedge clk);
                        if ($time-started>34us) $fatal(1,"late InitFC1 class %0d",cls);
                        for (int j=0;j<$bits(port[1].dut.dl.dv) && cls<3;j++)
                            if (port[1].dut.dl.dv[j] && port[1].dut.dl.dllps[32*j+6+:2]==1) begin
                                if (port[1].dut.dl.dllps[32*j+:8]!==8'(64+16*cls))
                                    $fatal(1,"InitFC1 order at class %0d",cls);
                                cls++;
                            end
                    end
                    $display("PASS full RP restart: first InitFC1 set received in %0d ps",$time-started);
                end
                wait(&dl && &l0 && gen[0]==COMMON && gen[1]==COMMON);
                @(negedge clk);
                if (!port[0].mem_p_valid || !port[0].dut.old_post ||
                    port[1].dut.dl.flow.pool[0].h_limit!=1 ||
                    port[1].dut.dl.flow.pool[0].d_limit!=PAYLOAD/16)
                    $fatal(1,"restart without a single available slot");
                csr(4,6);
                host_delay(100,L0);
                if (!pass) begin
                    // Fence the ninth write between two received Completions.
                    issue(0,CFG_WR,4,1,6);
                    wait(port[0].dut.tl.requester.queued==1); @(negedge clk);
                    issue(1,MWR,64'h42001820,1,32'hdead8008);
                    wait(port[0].dut.dl.posted_full && !port[1].dut.outstanding);
                    @(negedge clk);
                    if (port[1].dut.dl.credit_ok[0]) $fatal(1,"reserve slot over-advertised");
                    issue(0,CFG_RD,0,1,0);
                    wait(port[0].dut.tl.requester.queued==2 && !port[1].dut.outstanding);
                    @(negedge clk);
                end
            end
            stage=36;
            wait(drained==8); @(negedge clk); stage=35;
            if (!rsp_valid[0]) $fatal(1,"configuration write still blocked after eight writes");
            receive_data(0,0,1,0,0,1);
            if (rsp_valid[0]) $fatal(1,"configuration read passed the ninth write");
            stage=36;
            wait(drained==9); @(negedge clk);
            if (!rsp_valid[0]) $fatal(1,"configuration read still blocked after nine writes");
            if (port[0].mem_p_valid || port[0].dut.old_post) $fatal(1,"old RP writes");
            wait(port[1].dut.dl.flow.pool[0].h_limit==8);
            @(negedge clk);
            if (port[1].dut.dl.flow.pool[0].d_limit!=(PAYLOAD>=4096 ? 2047 : PAYLOAD/2))
                $fatal(1,"posted data credit after drain");
            stage=37;
            receive_data(0,1,1,32'h00051234);
            if (rsp_valid[0]) $fatal(1,"duplicate configuration response after DL_Down");
            enumerate_ep();
            issue(1,MRD,64'h42001800,9,0);
            for (int i=0;i<9;i++) pattern[32*i+:32]=32'hdead8000+i;
            receive_data(1,9,1,pattern);
            issue(1,MWR,64'h42001800,9,~pattern);
            issue(1,MRD,64'h42001800,9,0);
            receive_data(1,9,1,~pattern);
            $display("PASS DL_Down twice: successful Completions after writes 8 and 9, DMA resumed");
        end else if (MANAGE==12) begin
            int tx1, tx2;
            if (COMMON!=1 || FASTEST<2) $fatal(1,"requires BOOT_SPEED 1 and Gen2 support");
            // First withdraw the peer's offer, then restore it while
            // the RP is retry-limited, and finally negotiate Gen2.
            csr(12'h090,34);
            for (int n=0;n<3;n++) begin
                stage=29+n; tx1=0; tx2=0;
                csr(12'h070,32'hc0000020);
                wait(!l0[0]);
                while (!(&l0)) begin
                    @(negedge clk);
                    if (!(&dl) || !(&link)) $fatal(1,"lost DL during retry %0d",n);
                    if (gen[0]==1 && port[0].dut.phy.block_offset==4 && tx_valid[0][0] &&
                        (port[0].dut.phy.sent==OS_TS1 || port[0].dut.phy.sent==OS_TS2)) begin
                        for (int j=0;j<CONNECTED;j++)
                            if (tx_data[0][j*W+1+:5]!==(n==1 ? 5'd1 : 5'd3) || !tx_data[0][j*W+7])
                                $fatal(1,"retry %0d pin %0d rate %h",n,j,tx_data[0][j*W+:8]);
                        if (port[0].dut.phy.sent==OS_TS1) tx1++;
                        else tx2++;
                    end
                end
                if (tx1<8 || tx2<(n==2 ? 32 : 16) || gen[0]!=(n==2 ? 2 : 1) || gen[1]!=gen[0] ||
                    csr_rdata[0][31:30]!=1 || csr_rdata[0][27]) $fatal(1,"retry %0d L0 status %h",n,csr_rdata[0]);
                repeat(64) begin
                    @(negedge clk);
                    if (!(&l0)) $fatal(1,"extra Recovery after retrain %0d",n);
                end
                issue(0,MWR,BASE+256,32,pattern+n);
                issue(0,MRD,BASE+256,32,0); receive_data(0,32,1,pattern+n);
                issue(1,MWR,64'h42001100,32,~pattern-n);
                issue(1,MRD,64'h42001100,32,0); receive_data(1,32,1,~pattern-n);
                $display("PASS retry %0d Gen%0d, TS1/2 %0d/%0d, BAR and DMA",n,gen[0],tx1,tx2);
            end
            // A single command can still require several steps to
            // train intermediate rates with autonomous changes disabled.
            if (FASTEST>=3) begin
                stage=32;
                csr(12'h090,32+FASTEST); csr(12'h070,32'hc0000020);
                for (int g=3;g<=FASTEST;g++) begin
                    wait(!l0[0]); wait(l0[0]); @(negedge clk);
                    if (!(&dl) || gen[0]!=g || eq_entries[0]!=g-2 || eq_entries[1]!=g-2 ||
                        csr_rdata[0][31:30]!=1) $fatal(1,"lost directed step Gen%0d",g);
                end
                wait(&l0); @(negedge clk);
                issue(0,MRD,BASE+256,32,0); receive_data(0,32,1,pattern+2);
                issue(1,MRD,64'h42001100,32,0); receive_data(1,32,1,~pattern-2);
                $display("PASS one directed retrain Gen2 to Gen%0d after rate limit",FASTEST);
            end
        end else if (MANAGE==11) begin
            // Direct 2.5 -> 32 GT/s did not train either intermediate
            // rate. Disable bypass and request fresh EQ at each step.
            int starts, configs, expected;
            stage=28;
            if (COMMON!=5 || SEQUENTIAL) $fatal(1,"expected direct Gen5");
            cfg(1,12'h1a8,3); cfg(0,12'h1a8,1);
            csr(12'h1a8,3);
            if (csr_rdata[0]!==1) $fatal(1,"RP bypass disable");
            for (int target=1;target<=5;target+=(target==1 ? 2 : 1)) begin
                expected=eq_entries[0]+(target>1);
                starts=0; configs=0;
                if (target>1) csr(12'h124,1);
                csr(12'h090,32+target);
                repeat(8) @(negedge clk);
                if (!(&l0)) $fatal(1,"uncommanded speed change");
                csr(12'h070,32);
                wait(!l0[0]);
                while (!(&l0)) begin
                    @(negedge clk);
                    if (!(&dl) || !(&link)) $fatal(1,"lost link during speed change");
                    if (port[0].dut.phy.tx_step && port[0].dut.phy.block_offset==0 &&
                        port[0].dut.phy.rates[7]) begin
                        if (port[0].dut.phy.rates[5:1]!==rate_mask(target))
                            $fatal(1,"wrong rate offer Gen%0d",target);
                        if (port[0].dut.phy.sent==OS_TS1) begin
                            starts++;
                            if (port[0].dut.phy.eq[7]!==(target>1)) $fatal(1,"TS1 redo Gen%0d",target);
                        end
                        if (port[0].dut.phy.sent==OS_TS2) begin
                            configs++;
                            if (port[0].dut.phy.eq[7]!==(target==3) ||
                                port[0].dut.phy.eq[15]!==(target>=4)) $fatal(1,"EQ TS2 Gen%0d",target);
                        end
                    end
                end
                csr_addr=12'h124; #1;
                if (!starts || configs<(target==3 ? 32 : 128) || gen[0]!=target || gen[1]!=target ||
                    csr_rdata[0]!=0 ||
                    eq_entries[0]!=expected || eq_entries[1]!=expected)
                    $fatal(1,"Gen%0d, TS1/2 %0d/%0d, EQ %0d/%0d",target,starts,configs,eq_entries[0],eq_entries[1]);
                @(negedge clk);
                issue(0,MWR,BASE+256,32,pattern+target);
                issue(0,MRD,BASE+256,32,0); receive_data(0,32,1,pattern+target);
                issue(1,MWR,64'h42001100,32,~pattern-target);
                issue(1,MRD,64'h42001100,32,0); receive_data(1,32,1,~pattern-target);
                $display("PASS directed Gen%0d, TS1/2 %0d/%0d, EQ entries %0d, BAR and DMA",target,starts,configs,expected);
            end
            if (port[0].dut.eq_status!==12'hfff || port[1].dut.eq_status!==12'hfff)
                $fatal(1,"missing EQ results");
        end else if (MANAGE==9) begin
            // The configured target exceeds the partner's maximum speed.
            // A faster-than-Gen1 advert requires a speed handshake even
            // when both ends will eventually keep their current rate.
            int goal;
            bit change, notify;
            goal=BOOT_SPEED ? BOOT_SPEED : RP_MAX;
            change=COMMON>1 && goal!=COMMON;
            notify=RP_LANES>1 || RP_MAX>1;
            stage=27;
            csr(12'h070,32'hc0000420);
            wait(state[0]==RC_LOCK); @(negedge clk);
            if (port[0].dut.phy.rates[7]!==change) $fatal(1,"wrong speed_change on retrain");
            wait(state[0]==RC_CONFIG); @(negedge clk);
            if (port[0].dut.phy.rates[7]!==change) $fatal(1,"missing TS2 speed flag");
            wait(state[0]!=RC_CONFIG); @(negedge clk);
            if (state[0]!=(change ? RC_EIOS : RC_IDLE)) $fatal(1,"wrong Recovery path");
            wait(&l0); @(negedge clk);
            if (gen[0]!=COMMON || gen[1]!=COMMON || root_irq[0]!==notify || csr_rdata[0][31:30]!==2'(notify))
                $fatal(1,"peer rate cap %h",csr_rdata[0]);
            csr(12'h070,32'h40000000);
            cfg(0,12'h010,BASE[31:0] | 12);
            $display("PASS Gen%0d target, Gen%0d peer: speed_change=%b, stable speed",goal,COMMON,change);
        end else if (MANAGE==8) begin
            // Request training twice during one autonomous speed change.
            // Both causes must be visible when the first L0 is reached.
            stage=26;
            csr(12'h070,32'hc0000400);
            csr(12'h090,1);
            wait(state[0]==RC_LOCK); @(negedge clk);
            csr(12'h070,32'h420);
            if (!csr_rdata[0][27] || csr_rdata[0][5]) $fatal(1,"pending Link Training");
            wait(state[0]==RC_CONFIG); @(negedge clk);
            csr(12'h070,32'h420);
            wait(l0[0]); @(negedge clk);
            if (gen[0]!=1 || csr_rdata[0][27] || csr_rdata[0][31:30]!==3 || !root_irq[0])
                $fatal(1,"retrain during Recovery: %h IRQ=%b",csr_rdata[0],root_irq[0]);
            csr(12'h070,32'h40000400); #1;
            if (root_irq[0] || csr_rdata[0][31:30]!==2) $fatal(1,"management W1C");
            csr(12'h070,32'h80000000);
            repeat(96) begin
                @(negedge clk);
                if (!l0[0] || csr_rdata[0][31:30]) $fatal(1,"duplicate retrain");
            end
            cfg(0,12'h010,BASE[31:0] | 12);
            $display("PASS retrain in Recovery: one L0 return, both status bits, independent W1C");
        end else if (MANAGE==7) begin
            stage=25; expected_swing[0]=1; expected_swing[1]=3;
            cfg(1,12'h090,32'h180 | COMMON);
            csr(12'h090,32'ha1);
            repeat(6) @(negedge clk);
            if (port[0].dut.drive_margin || port[1].dut.drive_margin) $fatal(1,"TxMargin changed in L0");
            csr(12'h070,32);
            wait(state[0]==RC_CONFIG); @(negedge clk);
            // The second RcvrLock inside this same Recovery is not a
            // new sampling point, even if the link has changed speed.
            csr(12'h090,32'h121);
            wait(&l0 && gen[0]==1 && gen[1]==1); @(negedge clk);
            if (port[0].dut.drive_margin!=1) $fatal(1,"TxMargin resampled on speed change");
            expected_swing[0]=2; expected_swing[1]=4;
            cfg(1,12'h090,32'h201);
            csr(12'h070,32);
            wait(!l0[0]); wait(&l0); @(negedge clk);
            cfg(0,12'h010,BASE[31:0] | 12);
            $display("PASS TxMargin: deferred update, speed change and next retrain");
        end else if (MANAGE==5 || MANAGE==6) begin
            if (FASTEST<2) $fatal(1,"bandwidth notification needs two speeds");
            stage=18;
            if (MANAGE==6 && !HOST_ENUM) begin
                csr(12'h054,32'hfee01000); csr(12'h058,1);
                csr(12'h05c,32'hcafe); csr(12'h050,32'h10000);
            end
            csr(12'h070,32'hc0000800);
            if (COMMON==FASTEST) begin
                // Rewriting the current speed cannot generate a bandwidth
                // event. Direct a downshift before enabling an actual rise.
                csr(12'h090,FASTEST);
                csr_addr=12'h070; repeat(4) @(negedge clk);
                if (!(&l0) || |csr_rdata[0][31:30] || root_irq[0] || root_vectors!=expected_vectors)
                    $fatal(1,"event without a speed change");
                csr(12'h090,33); csr(12'h070,32'h820);
                wait(&l0 && gen[0]==1 && gen[1]==1); @(negedge clk);
                if (csr_rdata[0][31:30]!=1 || root_irq[0] || root_vectors!=expected_vectors)
                    $fatal(1,"unexpected IRQ on masked downshift");
                csr(12'h070,32'h40000800);
            end
            csr(12'h090,FASTEST);
            wait(&l0 && gen[0]==FASTEST && gen[1]==FASTEST); @(negedge clk);
            csr_addr=12'h070; #1;
            check_root_irq(MANAGE==6);
            if (csr_rdata[0][31:30]!=2)
                $fatal(1,"autonomous speed event");
            @(negedge clk);
            csr(12'h070,32'h80000400);
            if (root_irq[0]) $fatal(1,"autonomous status clear");
            csr(12'h090,33);
            csr(12'h070,32'h420);
            if (!csr_rdata[0][27]) $fatal(1,"training not pending");
            wait(&l0 && gen[0]==1 && gen[1]==1); repeat(2) @(negedge clk);
            check_root_irq(MANAGE==6);
            if (csr_rdata[0][31:30]!=1 || csr_rdata[0][27])
                $fatal(1,"directed speed event");
            csr(12'h070,32'h40000000);
            if (root_irq[0]) $fatal(1,"directed status clear");
            cfg(0,12'h010,BASE[31:0] | 12);
        end else if (MANAGE!=0 && MANAGE!=22) begin
            stage=8;
            if (RETIMER_TEST && COMMON>=4) begin
                csr(RM,16'h880a);
                wait (port[1].dut.rx_margin_valid[EP_PIN] &&
                      port[1].dut.rx_margin_cmd[15*EP_PIN+:15]=={8'h88,7'h0a});
                @(negedge clk);
                if (csr_rdata[0]!==32'h9c38880a) $fatal(1,"premature retimer response");
            end
            issue(0,MWR,BASE+128,32,pattern);
            csr(12'h070,32'h20);
            wait(!l0[0]); wait(&l0 && &dl); repeat(2) @(negedge clk);
            if (csr_rdata[0][30]!==(RP_LANES>1 || RP_MAX>1)) $fatal(1,"retrain management status");
            if (RETIMER_TEST && COMMON>=4) begin
                csr_addr=RM; #1;
                if (csr_rdata[0]!==32'h170a880a) $fatal(1,"Recovery Control SKP %h",csr_rdata[0]);
                @(negedge clk); csr(RM,16'h9c38);
            end
            issue(0,MRD,BASE+128,32,0); receive_data(0,32,1,pattern);
            if (COMMON>1 && MANAGE!=10) begin
                stage=9;
                if (DROP_MARGIN) begin
                    cfg(1,12'h090,EP_MAX|32);
                    csr(12'h090,COMMON|32);
                    margin_idle();
                    margin_pair(16'h0521,16'h061e,16'h8021,16'h801e);
                end
                csr(12'h090,MANAGE==4 ? 33 : 1);
                if (MANAGE==4) begin
                    repeat(20) @(negedge clk);
                    if (!(&l0) || gen[0]!=COMMON) $fatal(1,"ignored autonomous speed disable");
                end
                csr(12'h070,32'h20);
                wait(&l0 && gen[0]==1 && gen[1]==1); @(negedge clk);
                cfg(0,12'h010,BASE[31:0] | 12);
                if (DROP_MARGIN) begin
                    // Section 4.2.13.3 requires cleanup even after the rate drops.
                    cfg(0,12'h1e4,0);
                    cfg(0,EM,32'h0000061e);
                    csr_addr=RM; #1;
                    if (csr_rdata[0]!==32'h00000521) $fatal(1,"RP command lost on downshift");
                    @(negedge clk);
                    margin_pair(16'h9c38,16'h9c38,0,0);
                end
            end
            if (RESET_TEST) begin
                stage=10;
                csr(12'h03c,32'h00400000);
                wait(state[0]==HOT_RESET); @(negedge clk);
                if (link[0] || dl[0]) $fatal(1,"RP kept LinkUp in Hot Reset");
                if (MANAGE==10 && gen[0]!=COMMON) $fatal(1,"reset at wrong speed");
                wait(state[1]==HOT_RESET); @(negedge clk);
                if (link[1] || dl[1]) $fatal(1,"EP kept LinkUp after receiving Hot Reset");
                rate_recovery_cycles+=127001<<port[1].pclk_rate;
                repeat(80) @(negedge clk);
                if (|link || |dl || bar0[1] || bdf[1]) $fatal(1,"hot reset state");
                csr(12'h03c,0);
                wait(state[1]==DET_QUIET);
                wake=1; repeat(6) @(negedge clk); wake=0;
                wait(&dl && &l0 && (MANAGE!=10 || (gen[0]==COMMON && gen[1]==COMMON)));
                @(negedge clk);
                host_delay(100,L0);
                enumerate_ep();
                issue(0,MWR,BASE+128,32,~pattern);
                issue(0,MRD,BASE+128,32,0); receive_data(0,32,1,~pattern);
                stage=11;
                csr(12'h070,16);
                wait(state[0]==DISABLED && state[1]==DISABLED);
                wait(&tx_idle[0] && &tx_idle[1]);
                repeat(16) @(negedge clk);
                if (|link || |dl || state[1]!=DISABLED) $fatal(1,"disabled state");
                csr(12'h070,0);
                wait(state[0]==DET_QUIET);
                if (MANAGE==10 && CONNECTED>1) begin
                    // After both P1 commands, wake only one EP receiver.
                    wait(power[0]==2 && power[1]==2);
                    rp_activity='1;
                    ep_activity=EP_LANES'(1)<<EP_PIN;
                end else wake=1;
                repeat(12) @(negedge clk); wake=0;
                if (MANAGE==10 && CONNECTED>1) begin
                    if (state[1]==DISABLED) $fatal(1,"missed Electrical Idle exit on pin %0d",EP_PIN);
                    rp_activity=0; ep_activity=0;
                    $display("PASS Gen%0d x%0d Disabled exit at EP pin %0d",COMMON,CONNECTED,EP_PIN);
                end
                wait(&dl && &l0 && (MANAGE!=10 || (gen[0]==COMMON && gen[1]==COMMON)));
                @(negedge clk);
                enumerate_ep();
                issue(0,MWR,BASE+128,32,pattern);
                issue(0,MRD,BASE+128,32,0); receive_data(0,32,1,pattern);
            end
            if (MANAGE==3 || MANAGE==4) begin
                int before_return;
                before_return=eq_entries[0];
                stage=12;
                csr(12'h090,MANAGE==4 ? COMMON+32 : COMMON);
                if (MANAGE==4) begin
                    repeat(20) @(negedge clk);
                    if (!(&l0) || gen[0]!=1) $fatal(1,"uncommanded speed increase");
                end
                csr(12'h070,32);
                wait(&l0 && gen[0]==COMMON && gen[1]==COMMON); repeat(8) @(negedge clk);
                if (eq_entries[0]!=before_return || eq_entries[1]!=before_return)
                    $fatal(1,"discarded cached settings");
                if (DROP_MARGIN) begin
                    if (!port[0].saw_idle_margin || !port[1].saw_idle_margin)
                        $fatal(1,"missing Control SKP before SDS");
                    csr_addr=RM;
                    cfg(0,EM,32'h9c389c38);
                    if (csr_rdata[0]!==32'h9c389c38) $fatal(1,"RP command after upshift");
                    cfg(1,12'h090,EP_MAX);
                    $display("PASS margin cancellation at Gen1, Gen%0d Control SKP and both controls idle",COMMON);
                end
                issue(0,MRD,BASE+128,32,0); receive_data(0,32,1,pattern);
            end
        end
        if (POWER) begin
            stage=5;
            cfg(1,12'h044,3);
            if ((L1_TIMER_PORT==0 || L1_TIMER_PORT==1) && gen[0]>=3) begin
                int start_cycle, delay;
                time started;
                logic [2:0] speed;
                speed=gen[0];
                wait(state[L1_TIMER_PORT[0]]==L1_IDLE); @(negedge clk);
                start_cycle=cycles; started=$time;
                delay=6350000<<port[0].pclk_rate;
                host_cycles+=delay;
                repeat(delay) begin
                    @(negedge clk);
                    if (state[L1_TIMER_PORT[0]]!=L1_IDLE || !(&dl) || !d3[1])
                        $fatal(1,"early L1 exit at %0d clocks",cycles-start_cycle);
                    last_progress=cycles;
                end
                if ($time-started!=101600us) $fatal(1,"L1 wait %0d ps",$time-started);
                @(negedge clk);
                if (state[L1_TIMER_PORT[0]]!=RC_LOCK || !(&dl)) $fatal(1,"missed timed L1 exit");
                wait(&l0); @(negedge clk);
                if (!(&dl) || !d3[1] || gen[0]!=speed || gen[1]!=speed)
                    $fatal(1,"timed Recovery changed rate or D3hot");
                $display("PASS Gen%0d p%0d L1 timer: %0d clocks, same speed and D3hot",speed,L1_TIMER_PORT,delay);
            end
            if (PM_RESTART) begin
                bit reached_l1;
                wait(port[0].dut.pm.request_in); @(negedge clk);
                csr(12'h070,32);
                wait(state[0]==RC_LOCK);
                wait(l0[0] && port[0].dut.pm.request_in); @(negedge clk);
                fork
                    begin
                        wait(state[0]==L1_IDLE);
                        reached_l1=1;
                    end
                    begin
                        if (HOST_TIMING) begin
                            wait(state[0]==L1_IDLE && state[1]==L1_IDLE);
                            host_delay(10,L1_IDLE);
                        end
                        issue(0,CFG_RD,12'h044,1,0);
                        if (!reached_l1 || !(&dl)) $fatal(1,"TLP bypassed L1 negotiation");
                        receive_data(0,1,1,11);
                    end
                join
                $display("PASS PCI-PM: interrupted L1 agreement, configuration read and automatic wake");
            end
            wait(state[0]==L1_IDLE && state[1]==L1_IDLE);
            repeat(75) @(negedge clk);
            if (!(&dl) || !d3[1] || power[0]!=2 || power[1]!=2) $fatal(1,"L1 power");
            if (!PM_RESTART) host_delay(10,L1_IDLE);
            stage=6;
            if (MANAGE==7) begin
                expected_swing[0]=3;
                csr(12'h090,32'h1a1);
                if (state[0]!=L1_IDLE || port[0].dut.drive_margin!=2) $fatal(1,"early L1 update");
            end
            if (PM_POLL) begin
                bit reentered;
                int polls;
                fork
                    begin
                        wait(l0[1]);
                        wait(state[1]==L1_IDLE);
                        reentered=1;
                    end
                    begin
                        while (!reentered && polls<256) begin
                            cfg(0,12'h044,11);
                            polls++;
                        end
                        if (!reentered) $fatal(1,"D3hot reads starved L1");
                    end
                join
                $display("PASS D3hot: EP returned to L1 during %0d PMCSR reads",polls);
            end else cfg(0,12'h044,11);
            wait(state[0]==L1_IDLE && state[1]==L1_IDLE);
            repeat(75) @(negedge clk);
            cfg(1,12'h044,0);
            if (d3[1] || !(&l0)) $fatal(1,"wake");
            host_delay(10,L0);
            cfg(0,12'h010,BASE[31:0] | 12);
            if (POWER_CYCLE==2) begin
                // Hold the EP's Posted queue ahead of the Turn_Off Message.
                stage=23;
                issue(0,MWR,BASE+512,1,pattern);
                wait(port[1].mem_p_valid); @(negedge clk);
            end else stage=7;
            turn_off=1; @(negedge clk); turn_off=0;
            // Platform power manager, Base 5.0 section 5.3.3.2.1.
            if (POWER_CYCLE==2) begin
                do @(posedge clk); while (!(port[0].dut.tl.send_msg && port[0].dut.tx_ready[0]));
                @(negedge clk);
                host_delay(1,L0,1);
                if (|ack || |stop_ok || !port[1].mem_p_valid || port[0].dut.outstanding ||
                    !received_off || port[1].dut.dl.store.posted_level!=2)
                    $fatal(1,"expected a delivered, unacknowledged Turn_Off");
            end else if (EARLY_WAKE) begin
                wait(state[1]==L2_IDLE);
                @(negedge clk); restore_link=1;
                @(negedge clk); restore_link=0;
                if (power[1]==3 || stop_ok[1]) $fatal(1,"wake missed the P2 entry window");
                wait(state[1]==L2_WAKE || stop_ok[1]);
                @(negedge clk);
                if (state[1]!=L2_WAKE || stop_ok[1] || power[1]!=3 ||
                    ~tx_idle[1] !== (PINS'(1)<<EP_ZERO)) $fatal(1,"lost early EP wake");
                $display("PASS one-clock EP wake before P2, Beacon on pin %0d",EP_ZERO);
            end else begin
                wait(&ack);
                wait(state[0]==L2_IDLE && state[1]==L2_IDLE);
                if (POWER_CYCLE==1) begin
                    @(negedge clk);
                    repeat(((25<<port[0].pclk_rate)+3)/4) @(negedge clk); // >=100 ns
                    if (state[0]!=L2_IDLE || state[1]!=L2_IDLE) $fatal(1,"lost L2/L3 Ready");
                end
                wait(&stop_ok); @(negedge clk); stopped=1;
                #1us;
                if (!(&link) || !(&dl) || !(&ack) || bar0[1]!==BASE || |wake_req ||
                    power[0]!=3 || power[1]!=3 || !(&tx_idle[0]) || !(&tx_idle[1]))
                    $fatal(1,"P2 retention link=%b dl=%b ack=%b BAR=%h power=%d/%d wake=%b",
                           link,dl,ack,bar0[1],power[0],power[1],wake_req);
            end
            if (POWER_CYCLE!=0) begin
                rst_n=0; one_way_loss=0;
                #2;
                if (|link || |dl || |stop_ok || |port[0].term || |port[1].term)
                    $fatal(1,"asynchronous reset at power removal");
                stopped=0;
                start_ports();
                if (HOST_ENUM) check_ep_msi(TOTAL_MSI);
                issue(0,MWR,BASE+512,32,~pattern);
                issue(0,MRD,BASE+512,32,0); receive_data(0,32,1,~pattern);
                issue(1,MWR,64'h42001000,32,pattern);
                issue(1,MRD,64'h42001000,32,0); receive_data(1,32,1,pattern);
                $display("PASS power cycle: timeout=%b, reset, re-enumeration, BAR and DMA",POWER_CYCLE==2);
            end
        end
        if (POWER && POWER_CYCLE==0 && !EARLY_WAKE) begin
            for (int pin=0;pin<EP_LANES;pin++) begin
                ep_activity=EP_LANES'(1)<<pin;
                #2;
                if (wake_req!==2) $fatal(1,"EP wake missing on pin %0d",pin);
            end
            ep_activity=0;
            if (RP_LANES>1) begin
                rp_activity=~(RP_LANES'(1)<<RP_ZERO);
                #3;
                if (|wake_req) $fatal(1,"RP wake without Lane 0");
                stopped=0; repeat(6) @(negedge clk); stopped=1;
                if (!(&stop_ok)) $fatal(1,"L2 exit without Lane 0");
                rp_activity=0;
            end
            restore_link=1;
            #3;
            if (clk || wake_req!==(REMOTE_WAKE ? 2 : 1) || !(&stop_ok))
                $fatal(1,"no wake while PCLK stopped");
            stopped=0;
            if (REMOTE_WAKE) begin
                wait(state[1]==L2_WAKE); @(negedge clk); restore_link=0;
                #1;
                if (!wake_req[0] || !stop_ok[0] || stop_ok[1]) $fatal(1,"Beacon did not wake RP");
            end
        end
        if (POWER && POWER_CYCLE==0) begin
            wait(state[0]==DET_QUIET); @(negedge clk);
            // Restore any remaining failed wires before receiver detection.
            restore_link=0; one_way_loss=0;
            if (link[0] || dl[0] || stop_ok[0]) $fatal(1,"restoration failed to drop LinkUp");
            wait(power[0]!=3);
            if (power[0]!=0) $fatal(1,"illegal P2 exit");
            if (REMOTE_WAKE) wait(|detect[0]);
            else wait(power[0]==2 && port[0].dut.phy.pipe_ready);
            if (gen[0]!=1 || power[0]!=(REMOTE_WAKE ? 3 : 2)) $fatal(1,"Detect rate or power");
            if (!REMOTE_WAKE)
                ep_activity=(&port[1].expected_lanes) ? EP_LANES'(1) : ~port[1].expected_lanes;
            wait(state[1]==DET_QUIET); @(negedge clk); ep_activity=0;
            if (link[1] || dl[1] || stop_ok[1]) $fatal(1,"EP retained link after exit");
            if (REMOTE_WAKE && (power[1]!=3 || !(&tx_idle[1]))) $fatal(1,"P2 exit with active Beacon");
            if (REMOTE_WAKE) wait(|detect[1]);
            else wait(power[1]==2 && port[1].dut.phy.pipe_ready);
            if (gen[1]!=1 || power[1]!=(REMOTE_WAKE ? 3 : 2)) $fatal(1,"EP Detect rate or power");
            if (REMOTE_WAKE) begin
                wait(&dl && &l0); @(negedge clk);
                if (width[0]!=CONNECTED || width[1]!=CONNECTED) $fatal(1,"width after Beacon");
                host_delay(100,L0);
                enumerate_ep();
                issue(0,MWR,BASE+256,32,~pattern);
                issue(0,MRD,BASE+256,32,0); receive_data(0,32,1,~pattern);
                issue(1,MWR,64'h42001100,32,pattern);
                issue(1,MRD,64'h42001100,32,0); receive_data(1,32,1,pattern);
                $display("PASS Endpoint Beacon from channel pin %0d, re-enumeration, BAR and DMA",EP_ZERO);
            end
            $display("PASS L2 wake RP Lane 0 at pin %0d and EP %0d pins",RP_ZERO,EP_LANES);
        end
        if (msi_seen!=TOTAL_MSI || root_vectors!=expected_vectors) $fatal(1,"MSI count");
        if (HOST_ENUM) $display("MSI_COUNT %0d %0d",TOTAL_MSI,expected_vectors);
        $display("PASS controller Gen%0d x%0d W%0d reverse=%b: enumeration, BAR, RCB, DMA, MSI, margin=%b, PM=%b stress=%b management=%0d",
                 COMMON,CONNECTED,W,REVERSE,COMMON>=4,POWER,STRESS,MANAGE);
        $finish;
    end
    always @(posedge clk) begin
        cycles<=cycles+1;
        // During long-RTT EQ, charge the first microsecond after each
        // progress event to the global timeout. Keep the phase guard below.
        if (EQ_RTT>500 && (state[0]==EQ3 || state[1]==EQ2) &&
            cycles-last_progress>(63<<port[0].pclk_rate))
            eq_wait_cycles<=eq_wait_cycles+1;
        if (cycles>(1800000+762000*DETECT_WAITS)*SCALE+eq_wait_cycles+host_cycles+rate_recovery_cycles || cycles-last_progress>
            (stage==19 ? (1550000<<port[0].pclk_rate) :
             // Allow the initial preset, two retries and their feedback
             // even with a 99 us round trip at the fastest PCLK.
             (state[0]==EQ3 || state[1]==EQ2) ? (25600<<port[0].pclk_rate) :
             // Leave room for the +50% Hot Reset timeout and the TS1 exchange.
             state[1]==HOT_RESET ? (190000<<port[1].pclk_rate) :
            (state[0]==DET_WAIT || state[1]==DET_WAIT || state[0]==DET_QUIET || state[1]==DET_QUIET ?
             780000 : 18000)*SCALE))
            $fatal(1,"stage=%0d, states=%0d/%0d Gen=%0d/%0d FC=%0d/%0d PM=%0d/%0d TLP valid=%b/%b outstanding=%b/%b",
                stage,state[0],state[1],gen[0],gen[1],port[0].dut.dl.flow.state,port[1].dut.dl.flow.state,
                port[0].dut.pm.phase,port[1].dut.pm.phase,port[0].dut.tx_valid,port[1].dut.tx_valid,
                port[0].dut.outstanding,port[1].dut.outstanding);
    end
endmodule
