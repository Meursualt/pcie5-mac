// Each lane contributes 1, 2 or 4 symbols per native PCLK.
// The text protocol reserves 32 data bits and four K flags per lane.
// The alternative x1 test starts at the post-descrambler boundary.
module tb_peer #(
    parameter bit ROOT_PORT=0, PIPE=0, PRECODE=0, REVERSE=0, DYNAMIC=0, REJECT=0, PHASE1_ONLY=0,
    parameter int LANES=1, PINS=LANES, FIRST_PIN=0, TAGS=8, PAYLOAD=512, PIPE_WIDTH=32,
    parameter int F1=0, F2=0, F3=0, F4=0, parameter bit ALL_RATES=0
);
    timeunit 1ps;
    timeprecision 1ps;
    import pcie_pkg::*;
    localparam int W=8*PAYLOAD, T=W+160, B=PIPE_WIDTH/8, SHIFT=$clog2(4/B);
    bit clk, rst_n;
    bit [3:0] offset;
    // Data and K flags share the command word with an application
    // request. This keeps the packet clock entirely controlled by the peer.
    // Five optional bits per logical lane carry the post-buffer
    // RxStatus, SyncHeader and a lane-specific RxDataValid gap.
    // Mark a 00 SyncHeader, hold Posted / RAM traffic, or drop RxValid alone.
    bit [171+41*LANES:0] stimulus;
    wire drop_lock=stimulus[171+41*LANES];
    wire [36*LANES-1:0] output_lanes;
    bit [2:0] gen;
    wire [31:0] csr_rdata;
    wire [5:0] state;
    wire [PIPE_WIDTH*PINS-1:0] tx_data;
    wire [B*PINS-1:0] tx_k;
    wire repeat_detect, config_fault, rx_fault, pm_gap;
    wire [2:0] mps, tx_valid, tx_ready, rx_tlp_valid, rx_ready;
    wire [1:0] rejected_poison;
    wire [3*T-1:0] tx_tlp, rx_tlp;
    wire [32:0] tx_dwords, rx_dwords;
    wire [22:0] remote_features;
    wire [3:0] intx;
    wire root_irq, system_error, dl_up, dl_active, extended_sync, feature_valid, outstanding;
    wire recovery_req, fc_timeout, bad_tlp, bad_dllp, protocol_error, fc_error, overflow, malformed_tlp;
    wire replay_timeout, framing_error, replay_rollover;
    wire [3:0] errors;
    wire mem_p_valid, mem_np_valid, mem_rsp_ready, req_ready, req_error, irq_ready, rsp_valid, rsp_last;
    wire [63:0] mem_p_addr, mem_np_addr;
    wire mem_np_io, mem_np_write;
    wire [31:0] mem_np_wdata;
    wire [10:0] mem_p_len, mem_np_len, rsp_len;
    // A read has no write data. Use that field for full-sized MRds
    // and byte enables without changing the lane stimulus format.
    wire long_read=stimulus[40:38]==pcie_tlp_pkg::MRD && stimulus[143];
    wire [10:0] req_len=long_read ? stimulus[130:120] : 11'(stimulus[47:42])+1'b1;
    wire [7:0] req_be=long_read ? stimulus[119:112] : req_len==1 ? 8'h0f : 8'hff;
    wire [12:0] rsp_byte_count;
    wire [6:0] rsp_lower;
    wire [15:0] rsp_cookie;
    wire [3:0] mem_p_first_be, mem_p_last_be;
    wire [W-1:0] mem_p_data, rsp_data;
    wire [2:0] rsp_status;
    wire rsp_poisoned;
    bit [W-1:0] mem_rdata;
    bit mem_rsp_pending;
    wire mem_rsp_valid=mem_rsp_pending && !stimulus[170+41*LANES];
    bit [31:0] ram[0:1023];
    int writes;
    wire transactions_pending;
    wire mem_p_ready=!stimulus[169+41*LANES];
    wire rsp_ready=!stimulus[166+36*LANES];
    wire mem_np_ready=!stimulus[167+36*LANES];
    // A nonzero DW count marks an accepted application request.
    wire [108:0] np_access=mem_np_valid && mem_np_ready ?
        {mem_np_len,mem_np_io,mem_np_write,mem_np_addr,mem_np_write ? mem_np_wdata : 32'b0} : 0;
    wire [W+63:0] result=rsp_valid && rsp_ready ?
        {rsp_cookie,3'd0,rsp_poisoned,rsp_last,rsp_status,5'd0,rsp_len,3'd0,rsp_byte_count,1'b0,rsp_lower,rsp_data} : 0;
    wire tx_idle, tx_step, detect, link_up, in_l0, polarity;
    wire tx_start_block;
    wire [1:0] tx_header;
    wire [3:0] rate, power_down;
    wire pclk_stop_ok, pclk_wake_req, turn_off_ack, parity_mismatch;
    wire switch_now;
    bit [2:0] active_rate;
    function automatic int khz(input int code);
        case (code)
            0: khz=F1;
            1: khz=F2;
            2: khz=F3;
            3: khz=F4;
            default: khz=0;
        endcase
        if (!khz) khz=62500 << (code+SHIFT);
    endfunction
    always begin
        #(500000000/khz(active_rate)) clk=1;
        if (switch_now) active_rate=rate[2:0];
        #(500000000/khz(active_rate)) clk=0;
    end
`define APP_PORTS \
        .intx,.root_irq,.system_error,.csr_rdata,.csr_write(stimulus[41]),.csr_addr(stimulus[59:48]),.csr_be(4'hf),.csr_wdata(stimulus[143:112]), \
        .req_valid(stimulus[33]),.req_ready,.req_error,.req_op(stimulus[40:38]), \
        .req_addr(stimulus[111:48]),.req_target(stimulus[159:144]),.req_cookie(stimulus[63:48]),.req_len, \
        .req_first_be(req_be[3:0]),.req_last_be(req_be[7:4]),.req_data(W'(stimulus[143:112])), \
        .rsp_cookie,.rsp_byte_count,.rsp_lower, \
        .rsp_ready,.rsp_valid,.rsp_status,.rsp_last,.rsp_poisoned,.rsp_len,.rsp_data, \
        .transactions_pending,.mem_p_valid,.mem_p_ready,.mem_p_addr,.mem_p_len,.mem_p_data,.mem_p_first_be,.mem_p_last_be, \
        .mem_np_valid,.mem_np_ready,.mem_np_addr,.mem_np_len,.mem_np_io,.mem_np_write,.mem_np_wdata, \
        .mem_rsp_valid,.mem_rsp_ready,.mem_rdata,.mem_abort(1'b0), \
        .irq_valid(stimulus[32]),.irq_ready,.turn_off(stimulus[165+36*LANES]),.turn_off_ack

    if (PIPE) begin : physical
        wire [4:0] pclk_rate;
        wire clock_request, pclk_change_ack;
        bit pclk_change_ok, clock_switched;
        // The Python peer exchanges symbols only on the attached pins.
        // Unconnected pairs still participate in PCLK and power changes.
        localparam logic [PINS-1:0] CONNECTED=PINS'({LANES{1'b1}})<<FIRST_PIN;
        wire [8*PINS-1:0] m2p, p2m;
        wire [PIPE_WIDTH*PINS-1:0] rx_data;
        wire [B*PINS-1:0] rx_k;
        wire [2*PINS-1:0] headers, rx_header;
        wire [PINS-1:0] rx_data_valid, rx_start_block, termination;
        wire [3*PINS-1:0] status;
        wire [PINS-1:0] idle, step, start, detecting, invert, clock_ack, limits_ready;
        assign tx_header=headers[2*FIRST_PIN+:2];
        assign tx_idle=&idle;
        assign tx_step=step[FIRST_PIN];
        assign tx_start_block=start[FIRST_PIN];
        assign detect=detecting[FIRST_PIN];
        assign polarity=invert[FIRST_PIN];
        assign pclk_change_ack=clock_ack[FIRST_PIN];
        wire [2:0] trained_gen;
        bit [3:0] previous_power, previous_rate, idle_rate;
        bit prev_detect, phy_status, wait_limits;
        wire handshake=ALL_RATES || khz(rate)!=khz(previous_rate);
        wire same_change=rate!=previous_rate && !handshake;
        assign switch_now=same_change || (clock_request && clock_switched);
        bit [2:0] rx_status;
        time idle_start=0;
        // Start the timer at EIOS recognition (Base 5.0 section 4.2.4.3).
        // With 8-bit PIPE, COM IDL IDL qualifies one PCLK before the
        // peer asserts RxElecIdle. At Gen3+ it takes four 66h symbols.
        // A recognized EIOS remains valid if Rate changes in a gap
        // between the qualifying symbols and physical RxElecIdle.
        bit [2:0] eios_progress;
        wire eios_seen=eios_progress==4;
        wire [PIPE_WIDTH-1:0] first_word=rx_data[PIPE_WIDTH*FIRST_PIN+:PIPE_WIDTH];
        wire eios_word=first_word=={B{8'h66}};
        wire receiver_idle=stimulus[160] || eios_seen;
        // With unchanged PCLK, a rate command can complete without
        // a clock handshake. In both modes wait for the new PHY limits.
        always @(posedge clk) begin
            if (!rst_n || stimulus[160]) eios_progress<=0;
            else if (!stimulus[161] && !eios_seen) begin
                if (rate<2 && B==1) begin
                    if (rx_k[B*FIRST_PIN] && first_word[7:0]==COM) eios_progress<=1;
                    else if (eios_progress && rx_k[B*FIRST_PIN] && first_word[7:0]==IDL)
                        eios_progress<=eios_progress==2 ? 4 : 2;
                    else eios_progress<=0;
                end else if (rate>=2) begin
                    if (|stimulus[163:162])
                        eios_progress<=stimulus[163:162]==1 && eios_word ? B : 0;
                    else if (eios_progress) eios_progress<=eios_word ? eios_progress+B : 0;
                end
            end
            previous_power<=power_down;
            previous_rate<=rate;
            prev_detect<=detect;
            clock_switched<=clock_request;
            if (!rst_n || (phy_status && pclk_change_ack)) pclk_change_ok<=0;
            else if (rate!=previous_rate && handshake) pclk_change_ok<=1;
            if (!rst_n || phy_status) wait_limits<=0;
            else if (switch_now) wait_limits<=1;
            phy_status<=!rst_n || previous_power!=power_down || (detect && !prev_detect) ||
                        (wait_limits && (!pclk_change_ok || pclk_change_ack) && !phy_status && &limits_ready);
            rx_status<=detect ? 3'b011 : 0;
            if (rst_n) begin
                if (rate>=gen || (62500 << pclk_rate)!=khz(rate) || (detect && power_down!=2))
                    $fatal(1,"PHY command, rate=%d PCLK=%d power=%d",rate,pclk_rate,power_down);
                if (rate!=previous_rate && !(tx_idle && receiver_idle))
                    $fatal(1,"rate change before electrical idle tx_idle=%b rx_idle=%b",tx_idle,receiver_idle);
                if (clock_request && !pclk_change_ok) $fatal(1,"early clock request");
                if (link_up && tx_idle && receiver_idle) begin
                    if (!idle_start) begin idle_start=$time; idle_rate=previous_rate; end
                end else if (idle_start) begin
                    // L1 idle does not include a rate change.
                    if (rate!=idle_rate && ($time-idle_start<800ns || $time-idle_start>1ms))
                        $fatal(1,"Recovery.Speed idle %0d ps",$time-idle_start);
                    idle_start=0;
                end
            end
        end
        for (genvar i=0;i<PINS;i++) begin : lane
            localparam int J=REVERSE ? FIRST_PIN+LANES-1-i : i-FIRST_PIN;
            if (CONNECTED[i]) begin : attached
                wire [4:0] adjust=stimulus[168+36*LANES+5*J+:5];
                // 01/10 insert/remove SKP, 11 injects a disparity error.
                assign status[3*i+:3]=rx_status | {&adjust[4:3],adjust[4:3]};
                assign rx_header[2*i+:2]=stimulus[163:162] | adjust[2:1];
                assign rx_start_block[i]=stimulus[168+41*LANES] || |rx_header[2*i+:2];
                assign rx_data_valid[i]=!stimulus[161] && !adjust[0];
                assign rx_data[PIPE_WIDTH*i+:PIPE_WIDTH]=stimulus[164+36*J+:PIPE_WIDTH];
                assign rx_k[B*i+:B]=stimulus[196+36*J+:B];
                assign output_lanes[36*J+:36]={4'(tx_k[B*i+:B]),32'(tx_data[PIPE_WIDTH*i+:PIPE_WIDTH])};
            end else begin : absent
                assign status[3*i+:3]=0;
                assign rx_header[2*i+:2]=0;
                assign rx_start_block[i]=0;
                assign rx_data_valid[i]=0;
                assign rx_data[PIPE_WIDTH*i+:PIPE_WIDTH]=0;
                assign rx_k[B*i+:B]=0;
                always @(posedge clk) if (rst_n && (!idle[i] || start[i] || clock_ack[i]!=pclk_change_ack))
                    $fatal(1,"unconnected pin %0d left idle or missed clock change",i);
            end
            localparam int LOW_SCORES=REJECT && J==0 ? 3 : 0;
            pipe_sideband #(.PIN(i),.DYNAMIC_PRESETS(DYNAMIC),.REJECT_EVALS(LOW_SCORES)) bus(
                .clk,.rst_n,.link_up,.gen(active_rate+3'd1),.limits_ready(limits_ready[i]),
                .m2p(m2p[8*i+:8]),.p2m(p2m[8*i+:8]),.polarity(invert[i]));
            wire [17:0] expected_taps=bus.preset(PHASE1_ONLY ? 4 : 6,
                                                 DYNAMIC ? bus.fs : 40,DYNAMIC ? bus.lf : 12);
            always @(posedge clk) if (rst_n && CONNECTED[i]) begin
                if (bus.phase==2 && bus.commit && bus.addr==8 && m2p[8*i+1])
                    $fatal(1,"unexpected elastic buffer reset on lane %0d",J);
                if (power_down==3 && !tx_idle) begin
                    if (ROOT_PORT || idle[i]!=(J!=0) || start[i] || detecting[i])
                        $fatal(1,"Beacon on wrong lane %0d",J);
                end else if ({idle[i],step[i],start[i],detecting[i],invert[i],clock_ack[i]}!==
                    {tx_idle,tx_step,tx_start_block,detect,polarity,pclk_change_ack})
                    $fatal(1,"inconsistent lane %0d PIPE signals",J);
                if (tx_start_block && headers[2*i+:2]!==tx_header) $fatal(1,"lane %0d header",J);
                if ($test$plusargs("deemphasis") && state==POLL_COMPLIANCE && !tx_idle && tx_step &&
                    bus.taps!==18'(csr_rdata[16]))
                    $fatal(1,"Gen2 lane %0d de-emphasis %0d status %0b",J,bus.taps,csr_rdata[16]);
                if (DYNAMIC && !tx_idle && trained_gen>=3 && bus.queries!=11)
                    $fatal(1,"lane %d incomplete PHY table",J);
                if (in_l0 && dl_active && trained_gen>=3 &&
                    (bus.taps!==expected_taps || bus.evaluations[trained_gen]!=(PHASE1_ONLY ? 0 : LOW_SCORES+1)))
                    $fatal(1,"lane %0d taps=%h evaluations=%0d",J,bus.taps,bus.evaluations[trained_gen]);
            end
        end
        pcie_controller #(.LANES(PINS),.PIPE_WIDTH(PIPE_WIDTH),.MAX_PAYLOAD(PAYLOAD),.ROOT_PORT(ROOT_PORT),.TAGS(TAGS),
            .PCLK_GEN1_KHZ(F1),.PCLK_GEN2_KHZ(F2),.PCLK_GEN3_KHZ(F3),.PCLK_GEN4_KHZ(F4),
            .HANDSHAKE_ALL_RATES(ALL_RATES),.DYNAMIC_PRESETS(DYNAMIC),.MIN_FOM(8'd160),.REQUEST_PRECODE(PRECODE),.ROOT_ID(16'h0008)) dut(
            .clk,.rst_n,.enable(1'b1),.wake(stimulus[164+36*LANES]),.pclk_stop_ok,.pclk_wake_req,
            .phy_status({PINS{phy_status}}),.rx_status(status),.rx_termination(termination),
            .rx_elec_idle({PINS{stimulus[160]}} | ~CONNECTED),
            .rx_valid({PINS{!stimulus[160] && !drop_lock && power_down==0}} & CONNECTED),
            .rx_data_valid,.rx_start_block,.rx_header,.rx_data,.rx_k,
            .tx_data,.tx_k,.tx_detect_rx(detecting),.tx_elec_idle(idle),.tx_data_valid(step),
            .tx_start_block(start),.tx_header(headers),
            .power_down,.rate,.pclk_rate,.pclk_change_ok({PINS{pclk_change_ok}}),
            .clock_switched,.clock_request,.pclk_change_ack(clock_ack),
            .m2p,.p2m,.state,.gen(trained_gen),.link_up,.in_l0,.dl_active,.errors,`APP_PORTS);
        assign repeat_detect=state==pcie_pkg::DET_WAIT;
        assign pm_gap=drop_lock && dut.got_eios &&
                      !(|(CONNECTED & (dut.rx_valid | dut.rx_elec_idle | dut.idle_sync)));
        assign config_fault=state>=pcie_pkg::CFG_WIDTH_START && state<=pcie_pkg::CFG_IDLE &&
                            &stimulus[171+36*LANES+:2];
        always @(posedge clk) if (in_l0 &&
            (dut.link_width!==LANES || dut.active!==CONNECTED || termination!==(ROOT_PORT ? '1 : CONNECTED)))
            $fatal(1,"negotiated x%0d, active %h, terminated %h",dut.link_width,dut.active,termination);
        // Count actual transfers after the first received Idle.
        // Exclude SKPs, header gaps and the symbols occupied by EDS.
        int idle_sent;
        bit waiting;
        wire at_idle=state==pcie_pkg::CFG_IDLE || state==pcie_pkg::RC_IDLE;
        always @(posedge clk) begin
            waiting<=at_idle;
            if (!at_idle || !dut.phy.training.idle_seen) idle_sent<=0;
            else if (dut.tx_take) idle_sent<=idle_sent+B-
                ((rate>=2 && dut.stream_paused) ? (4+LANES-1)/LANES : 0);
            if (waiting && in_l0 && idle_sent<16)
                $fatal(1,"only %0d Idle symbols after first Idle at Gen%0d",idle_sent,trained_gen);
        end
        assign parity_mismatch=|(dut.parity_error | dut.first_parity_error | dut.second_parity_error);
        assign bad_tlp=dut.bad_tlp;
        assign bad_dllp=dut.bad_dllp;
        assign protocol_error=dut.protocol_error;
        assign fc_error=dut.fc_error;
        assign replay_timeout=dut.replay_timeout;
        assign recovery_req=dut.recovery_req;
        assign fc_timeout=dut.dl.fc_timeout;
        assign framing_error=dut.framing_error;
        assign rx_fault=(dut.rx_error || framing_error) && !config_fault;
    end else begin : stream
        assign pm_gap=0;
        assign rx_fault=0;
        assign repeat_detect=0;
        assign config_fault=0;
        assign output_lanes={tx_k,tx_data};
        assign tx_start_block=0;
        assign tx_header=0;
        assign polarity=0;
        assign rate=0;
        assign power_down=0;
        assign parity_mismatch=0;
        assign fc_timeout=0;
        assign pclk_stop_ok=0;
        assign pclk_wake_req=0;
        assign switch_now=0;
        assign tx_idle=0;
        assign tx_step=1;
        assign detect=0;
        assign link_up=rst_n;
        assign in_l0=rst_n;
        wire [pcie_tlp_pkg::POST_CFG_W-1:0] posted_cfg, rx_posted_cfg;
        wire [41:0] io_cfg;
        wire [2:1] rx_oversize;
        wire rx_np_upstream, old_post;
        wire [6:0] rx_cpl_level;
    wire [3:0] rx_cpl_prior;
        pcie_dl #(.POST_CFG_W(pcie_tlp_pkg::POST_CFG_W),.ROOT_PORT(ROOT_PORT),.LANES(1),.MAX_PAYLOAD(PAYLOAD),.CPL_DEPTH(64)) dl(
            .posted_cfg,.io_cfg,.rx_posted_cfg,.rx_np_upstream,.old_post,.rx_cpl_prior,.rx_cpl_level,.rx_oversize,
            .clk,.rst_n,.link_up(rst_n),.in_l0(rst_n),.tx_hold(1'b0),.capture_data(rst_n),
            .gen,.mps,.link_width(5'd1),.pclk_rate(5'(gen)-5'd1),.tx_k,
            .symbol_step(rst_n),.tx_take(rst_n),.pause_req(1'b0),.block_offset(offset),.tx_data,
            .rx_valid(rst_n),.block_start(offset==0),.os_boundary(1'b0),.rx_error(1'b0),
            .rx_data(stimulus[31:0]),.rx_k(stimulus[37:34]),.link_disable(1'b0),.feature_enable(1'b1),.extended_sync,
            .dl_up,.dl_active,.feature_valid,.remote_features,.tx_valid,.tx_ready,.tx_tlp,.tx_dwords,
            .rejected_poison,.rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,.pm_valid(1'b0),.pm_type(8'd0),
            .block_tlp(1'b0),.ack_only(1'b0),.aspm_reject(1'b0),.outstanding,.recovery_req,
            .bad_tlp,.bad_dllp,.protocol_error,.fc_error,.overflow,.malformed_tlp,
            .replay_timeout,.replay_rollover,.framing_error);
        pcie_tl #(.LANES(1),.MAX_PAYLOAD(PAYLOAD),.ROOT_PORT(ROOT_PORT),.ROOT_ID(16'h0008)) dut(
            .posted_cfg,.io_cfg,.rx_posted_cfg,.rx_np_upstream,.old_post,.rx_cpl_prior,.rx_cpl_level,.rx_oversize,
            .clk,.rst_n,.tick_us(1'b0),.cpl_tick_us(1'b0),.link_up(rst_n),.dl_up,.dl_active,.outstanding,.aspm_reject(1'b0),
            .state(pcie_pkg::L0),.gen,.link_width(5'd1),.tx_precode(1'b0),
            .feature_valid,.remote_features,.eq_status(12'hfff),.eq_event(3'b0),.enhanced_rx(2'b0),
            .bw_event(2'b0),.gen2_deemphasis(1'b0),.retimers(2'b0),.lane_error(1'b0),
            .parity_error(1'b0),.first_parity_error(1'b0),.second_parity_error(1'b0),
            .trained_presets(15'h444),.margin_status(16'h9c38),.mps,.extended_sync,
            .correctable({bad_tlp,bad_dllp || replay_timeout || replay_rollover || framing_error}),
            .fatal_error({overflow || malformed_tlp,protocol_error || fc_error}),.errors,
            .tx_valid,.tx_ready,.tx_tlp,.tx_dwords,.rejected_poison,.rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,
            `APP_PORTS);
    end
`undef APP_PORTS

    always @(posedge clk) if (rst_n) begin
        offset<=offset+4;
        // The host matches every fatal or non-fatal event to an injected packet.
        if (recovery_req!==(fc_timeout || framing_error) || req_error || errors[0]!==(bad_tlp || bad_dllp || replay_timeout || config_fault || rx_fault))
            $fatal(1,"unexpected error %b",errors);
        if (mem_rsp_ready && mem_rsp_valid) mem_rsp_pending<=0;
        if (mem_p_valid && mem_p_ready) begin
            writes++;
            for (int i=0;i<mem_p_len;i++) begin
                logic [3:0] be;
                be=i==0 ? mem_p_first_be : i==mem_p_len-1 ? mem_p_last_be : 4'hf;
                for (int j=0;j<4;j++) if (be[j])
                    ram[mem_p_addr[11:2]+i][8*j+:8]<=mem_p_data[32*i+8*j+:8];
            end
        end
        if (mem_np_valid && mem_np_ready) begin
            mem_rsp_pending<=1;
            for (int i=0;i<mem_np_len;i++) mem_rdata[32*i+:32]<=ram[mem_np_addr[11:2]+i];
        end
    end
    task automatic set_compliance(input bit level, enter);
        stimulus[143:112]={19'b0,level,7'b0,enter,4'd2};
        stimulus[41]=1;
        @(negedge clk); stimulus[41]=0;
    endtask
    initial if ($test$plusargs("deemphasis")) begin
        #24ms; $fatal(1,"Gen2 compliance timeout");
    end
    initial begin
        if (!$value$plusargs("gen=%d",gen)) gen=5;
        if ($test$plusargs("params")) begin
            // Match the elaboration parameters in peer.py before training.
            $display("PARAMS %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d",
                ROOT_PORT,PIPE,PRECODE,LANES,PIPE_WIDTH,PINS,FIRST_PIN,TAGS,REVERSE,PAYLOAD,
                DYNAMIC,REJECT,PHASE1_ONLY,ALL_RATES,F1,F2,F3,F4);
            $finish;
        end
        repeat(4) @(negedge clk); rst_n=1;
        if ($test$plusargs("deemphasis")) begin
            // Write the next Gen2 level while the current pattern is live.
            wait(detect); @(negedge clk);
            stimulus[160]=1;
            stimulus[59:48]=12'h090;
            for (int level=0;level<2;level++) begin
                set_compliance(level[0],1);
                wait(state==POLL_COMPLIANCE && rate==1 && tx_step && !tx_idle);
                @(negedge clk);
                if (csr_rdata[16]!==level[0] || csr_rdata[12]!==level[0])
                    $fatal(1,"Gen2 Compliance level=%0d Link Control/Status 2=%h",level,csr_rdata);
                set_compliance(!level[0],1);
                // Leave time for a full three-register PIPE write.
                repeat(32) @(negedge clk);
                if (csr_rdata[16]!==level[0] || csr_rdata[12]!==~level[0])
                    $fatal(1,"active Gen2 level followed a future setting");
                set_compliance(!level[0],0);
                wait(state==POLL_ACTIVE && rate==0 && tx_step && !tx_idle);
                @(negedge clk);
            end
            $display("PASS Gen2 Compliance: both de-emphasis levels, PIPE settings and Link Status 2");
        end else while ($fscanf(32'h80000000,"%h",stimulus)==1) begin
            if (repeat_detect) begin
                // Hold the input over the entire timer, clocking real RTL.
                time began;
                began=$time;
                do @(negedge clk); while (repeat_detect);
                if ($time-began<12ms || $time-began>18ms) $fatal(1,"Detect wait %0t",$time-began);
            end
            #1;
            $display("%h %0h %0d %0h %h",output_lanes,
                {np_access,mem_p_valid,transactions_pending,rx_fault,root_irq,intx,errors[3],fc_error,protocol_error,bad_dllp,fc_timeout,errors[2],system_error,errors[1],in_l0,pclk_wake_req,parity_mismatch,mem_np_valid,turn_off_ack,pclk_stop_ok,power_down,replay_timeout,tx_start_block,tx_header,
                 switch_now,rate[2:0],polarity,tx_idle,tx_step,detect,link_up,bad_tlp,
                 req_ready,irq_ready,dl_active},writes,result,{pm_gap,csr_rdata});
            $fflush();
            @(negedge clk);
        end
        $finish;
    end
endmodule
