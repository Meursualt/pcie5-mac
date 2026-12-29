// Single-function PCIe configuration space. Addresses are byte offsets,
// writes use one enable per byte; reads return a complete little-endian DW.
module pcie_config #(
    parameter bit ROOT_PORT=0, REQUEST_PRECODE=0,
    parameter int LANES=4, MAX_GEN=5, MAX_PAYLOAD=128, BAR0_BYTES=4096,
    parameter logic [15:0] VENDOR_ID=16'h1234, DEVICE_ID=16'h0005,
    parameter logic [23:0] CLASS_CODE=24'hff0000,
    parameter logic [15:0] ROOT_ID=0
) (
    input  logic clk, rst_n, hot_reset,
    input  logic write,
    input  logic [11:0] addr,
    input  logic [3:0] be,
    input  logic [31:0] wdata,
    input  logic [15:0] target_id,
    output logic [31:0] rdata,
    input  logic [5:0] state,
    input  logic [2:0] gen,
    input  logic [4:0] link_width,
    input  logic link_up, dl_up, dl_active, tx_precode,
    input  logic [11:0] eq_status,
    input  logic [2:0] eq_event,
    input  logic [1:0] enhanced_rx, bw_event,
    input  logic gen2_deemphasis,
    input  logic [1:0] retimers,
    input  logic [LANES-1:0] lane_error, parity_error,
    input  logic [LANES-1:0] first_parity_error, second_parity_error,
    input  logic [LANES*15-1:0] trained_presets,
    input  logic feature_valid, transactions_pending,
    input  logic [22:0] remote_features,
    input  logic [3:0] errors,
    input  logic rx_poison, rx_poison_cpl, signaled_ca, received_ca, received_ur, sent_serr, pme,
    input  logic [15:0] pme_id,
    input  logic [2:0] remote_errors, report,
    output logic system_error, legacy_irq, root_msi_write,
    input  logic [LANES*16-1:0] margin_status,
    input  logic [9:0] slot_power,
    output logic [LANES*16-1:0] margin_control,
    output logic [15:0] bdf,
    output logic [63:0] bar0,
    output logic [7:0] secondary_bus, subordinate_bus,
    output logic [31:0] io_base, io_limit, mem_window, pref_window, pref_upper_base, pref_upper_limit,
    output logic memory_enable, bus_master, io_enable, serr_enable, isa_enable, timeout_disable, rcb_128,
    output logic [1:0] window_enable,
    output logic [3:0] report_enable,
    output logic [2:0] mps, next_mps, mrrs, target_speed,
    output logic retrain, link_disable, bridge_reset, extended_sync, d3hot,
    output logic force_eq, disable_bypass, enter_compliance, modified_compliance, compliance_sos,
    output logic [3:0] compliance_preset,
    output logic [2:0] tx_margin,
    output logic select_deemphasis, auto_speed_disable,
    output logic msi_enable,
    output logic [63:0] msi_address,
    output logic [15:0] msi_data
);
    import pcie_pkg::*;
    localparam logic [2:0] MPS_CAP=3'($clog2(MAX_PAYLOAD/128));
    localparam logic [63:0] BAR_MASK=~(64'(BAR0_BYTES)-1'b1);
    localparam bit BW=ROOT_PORT && (LANES>1 || MAX_GEN>1);
    if (BAR0_BYTES<128 || (BAR0_BYTES & (BAR0_BYTES-1))!=0)
        initial $fatal(1,"BAR0_BYTES must be a power of two >= 128");
    if (MAX_PAYLOAD<128 || MAX_PAYLOAD>4096 || (MAX_PAYLOAD & (MAX_PAYLOAD-1))!=0)
        initial $fatal(1,"Unsupported Max Payload Size");

    logic [15:0] command, dev_ctl, link_ctl, link_ctl2;
    logic [3:0] dev_status;
    logic [7:0] interrupt_line, primary_bus, cache_line_size;
    logic [1:0] bandwidth;
    logic [LANES-1:0] lane_status, local_parity, first_parity, second_parity;
    logic [2:0] saved_requests;
    logic perform_eq, eq_irq_enable, eq_phase_q, poll_config_q;
    // 4.2.6.4.2.1-2. The first cycle of equalization already reports
    // the cleared command and request, alongside the new phase status.
    wire first_phase=state==(ROOT_PORT ? EQ1 : EQ0);
    wire [2:0] clear_eq=first_phase && !eq_phase_q ? 3'd1<<(gen-3) : 0;
    wire [2:0] eq_requests=saved_requests & ~clear_eq;
    wire eq_command=perform_eq && !(|clear_eq);
    logic was_l0, retrain_busy;
    logic active_q, active_changed, notify_change;
    logic [3:0] root_control;
    logic [15:0] pme_source, next_pme;
    logic pme_status, pme_pending, pme_enable, bridge_parity, bridge_serr, primary_serr;
    logic [15:0] pci_status;
    wire [15:0] pci_events={rx_poison,ROOT_PORT ? |remote_errors[2:1] : sent_serr,
        received_ur,received_ca,signaled_ca,2'b0,
        rx_poison_cpl && (ROOT_PORT ? bridge_parity : command[6]),8'b0};
    // Base 5.0 Fig. 6-3. Secondary errors pass the bridge forwarding
    // gate first. Device Status records locally detected errors only.
    wire [2:0] forwarded=bridge_serr ? remote_errors &
        (report_enable[2:0] | {serr_enable,serr_enable,1'b0}) : 0;
    wire [2:0] root_messages=forwarded | report;
    assign system_error=ROOT_PORT && |(root_control[2:0] & root_messages);
    wire [31:0] mask={{8{be[3]}},{8{be[2]}},{8{be[1]}},{8{be[0]}}};
    wire [31:0] merged=(rdata & ~mask) | (wdata & mask);
    wire [31:0] clear_bits=write ? wdata & mask : 0;
    wire [11:0] offset={addr[11:2],2'b0};
    // L1 can enter RcvrLock on the same edge as a local command write.
    wire write_eq=ROOT_PORT && MAX_GEN>=3 && write && offset==12'h124 && be[0];
    assign force_eq=write_eq ? wdata[0] : eq_command;
    // On L1 exit the first L0 launches the pending software retrain.
    wire trained=state==L0 && !was_l0 && !retrain;
    wire training=(state>=CFG_WIDTH_START && state<=CFG_IDLE) ||
                  (state>=RC_LOCK && state<=EQ3) || state==RC_EXIT || state==DIRECT_EXIT;
    wire ask_retrain=ROOT_PORT && offset==12'h070 && clear_bits[5];
    // EIOS can win the L0 exit. Keep Training visible through the
    // shared L1/L2 handshake, but reissue only on the L1 path.
    wire pm_handshake=state==PM_EXIT || state==PM_EIOS || state==PM_WAIT;
    wire pm_pending=dl_up && retrain_busy && (pm_handshake || state==L1_ENTRY);
    wire [1:0] link_bw=bandwidth | {1'b0,BW && dl_up && trained && retrain_busy};
    wire [15:0] link_status={link_bw,ROOT_PORT && dl_active,1'b1,ROOT_PORT && (training || retrain || pm_pending),
                             1'b0,1'b0,link_width,1'b0,gen};
    wire [15:0] link_status2={8'b0,retimers,eq_requests[0],eq_status[3:0],gen==2 && gen2_deemphasis};
    wire [15:0] cmd_mask=ROOT_PORT ? 16'h0547 : 16'h0546;
    wire [15:0] lnk_mask=(ROOT_PORT ? 16'h00d0 : 16'h00c8) | (BW ? 16'h0c00 : 0);
    // The bridge still decodes downstream addresses for local UR in D3hot.
    assign window_enable=command[1:0];
    assign io_enable=command[0] && !d3hot;
    assign memory_enable=command[1] && !d3hot;
    assign bus_master=command[2] && !d3hot;
    assign serr_enable=command[8];
    assign report_enable=dev_ctl[3:0];
    assign mps=dev_ctl[7:5];
    // A new Completion registered on the write edge uses the new limit.
    assign next_mps=write && offset==12'h068 && be[0] && wdata[7:5]<=MPS_CAP ? wdata[7:5] : mps;
    assign mrrs=dev_ctl[14:12];
    assign rcb_128=link_ctl[3];
    assign extended_sync=link_ctl[7];
    assign link_disable=link_ctl[4];
    assign target_speed=link_ctl2[2:0];
    assign auto_speed_disable=link_ctl2[5];
    assign enter_compliance=link_ctl2[4];
    assign select_deemphasis=MAX_GEN>1;
    // 4.2.6.2.3: Clear on entry only. Later RP writes select the next Recovery margin.
    wire clear_tx_margin=state==POLL_CONFIG && !poll_config_q;
    assign tx_margin=clear_tx_margin ? 0 : link_ctl2[9:7];
    assign modified_compliance=link_ctl2[10];
    assign compliance_sos=link_ctl2[11];
    assign compliance_preset=link_ctl2[15:12];
    wire [2:0] clear_request={offset==12'h1ac && clear_bits[4],
        offset==12'h16c && clear_bits[4],offset==12'h090 && clear_bits[21]};
    wire [1:0] clear_bandwidth=offset==12'h070 ? clear_bits[31:30] : 0;
    wire clear_change=offset==12'h078 && clear_bits[24];
    wire clear_pme=offset==12'h080 && clear_bits[16];
    // Software must withdraw a command even after downshifting below
    // 16 GT/s. Accept only an atomic No Command there (4.2.13.3).
    wire clear_margin=&be[1:0] && (wdata[15:0] & 16'hff7f)==16'h9c38;
    // One vector, independent edges. Clearing a queued PME can expose
    // the next requester without a low cycle on the status bit.
    wire [6:0] causes={eq_requests & {3{eq_irq_enable}},link_bw & link_ctl[11:10],
                       active_changed && notify_change,pme_status && root_control[3]};
    logic [6:0] previous_causes;
    wire int_pending=ROOT_PORT && !msi_enable && |causes;
    assign legacy_irq=int_pending && !command[10];
    assign root_msi_write=ROOT_PORT && msi_enable && |(causes & ~previous_causes);
    always_ff @(posedge clk)
        if (!rst_n || hot_reset || !msi_enable) previous_causes<=0;
        else previous_causes<=causes & ~{clear_request,clear_bandwidth,clear_change,clear_pme};

    // Lay out the four per-lane tables in wire order. Short last
    // register words are zero-extended by the 32-bit read.
    wire [LANES*16-1:0] entry3;
    wire [LANES*8-1:0] entry4, entry5;
    wire [LANES*32-1:0] margin;
    for (genvar i=0;i<LANES;i++) begin : lane
        assign entry3[16*i+:16]={1'b0,trained_presets[15*i+12+:3],
            ROOT_PORT ? 4'd4 : trained_presets[15*i+:4],ROOT_PORT ? 8'h04 : 8'h00};
        assign entry4[8*i+:8]=ROOT_PORT ? 8'h44 : {trained_presets[15*i+4+:4],4'b0};
        assign entry5[8*i+:8]=ROOT_PORT ? 8'h44 : {trained_presets[15*i+8+:4],4'b0};
        assign margin[32*i+:32]={margin_status[16*i+:16],margin_control[16*i+:16]};
    end
    always @* begin
        rdata=0;
        case (offset)
            12'h000: rdata={DEVICE_ID,VENDOR_ID};
            12'h004: rdata={16'h0010 | (ROOT_PORT ?
                {1'b0,primary_serr,10'b0,int_pending,3'b0} : pci_status),command};
            12'h008: rdata={ROOT_PORT ? 24'h060400 : CLASS_CODE,8'h01};
            12'h00c: rdata={15'b0,ROOT_PORT,8'b0,cache_line_size};
            12'h010: if (!ROOT_PORT) rdata=bar0[31:0] | 32'hc;
            12'h014: if (!ROOT_PORT) rdata=bar0[63:32];
            12'h018: if (ROOT_PORT) rdata={8'h00,subordinate_bus,secondary_bus,primary_bus};
            12'h01c: if (ROOT_PORT) rdata={pci_status,io_limit[15:12],4'h1,io_base[15:12],4'h1};
            12'h030: if (ROOT_PORT) rdata={io_limit[31:16],io_base[31:16]};
            12'h020: if (ROOT_PORT) rdata=mem_window;
            12'h024: if (ROOT_PORT) rdata=pref_window;
            12'h028: if (ROOT_PORT) rdata=pref_upper_base;
            12'h02c: rdata=ROOT_PORT ? pref_upper_limit : {DEVICE_ID,VENDOR_ID};
            12'h034: rdata=32'h40;
            12'h03c: rdata={9'b0,bridge_reset,3'b0,isa_enable,bridge_serr,bridge_parity,
                           7'b0,ROOT_PORT,interrupt_line};
            // PCI Power Management v3, D0 and D3hot, No_Soft_Reset.
            12'h040: rdata=ROOT_PORT ? 32'h48135001 : 32'h00135001;
            12'h044: rdata={23'b0,pme_enable,4'b0,1'b1,1'b0,{2{d3hot}}};
            // MSI, one 64-bit message address and one vector.
            12'h050: rdata={15'h0040,msi_enable,16'h6005};
            12'h054: rdata=msi_address[31:0];
            12'h058: rdata=msi_address[63:32];
            12'h05c: rdata={16'b0,msi_data};
            // PCI Express Capability v2.
            12'h060: rdata={8'b0,ROOT_PORT ? 4'h4 : 4'h0,4'h2,16'h0010};
            12'h064: rdata={4'b0,ROOT_PORT ? 10'b0 : slot_power,2'b0,1'b1,
                             3'b0,ROOT_PORT ? 6'b0 : 6'h3f,3'b0,MPS_CAP};
            12'h068: rdata={10'b0,transactions_pending,1'b0,dev_status,dev_ctl};
            // Base 5.0 5.4.1.1: discourage legacy software from enabling unsupported L0s.
            12'h06c: rdata={9'b0,1'b1,BW,ROOT_PORT,5'b0,3'b111,2'b0,6'(LANES),4'(MAX_GEN)};
            12'h070: rdata={link_status,link_ctl};
            // Fixed attachment. Presence Detect State is always set.
            12'h078: if (ROOT_PORT) rdata={7'b0,active_changed,1'b0,1'b1,9'b0,notify_change,12'b0};
            12'h07c: if (ROOT_PORT) rdata={28'b0,root_control};
            12'h080: if (ROOT_PORT) rdata={14'b0,pme_pending,pme_status,pme_source};
            12'h084: rdata=ROOT_PORT ? 32'h00110000 : 32'h00110010;
            12'h088: rdata={27'b0,timeout_disable,4'b0};
            12'h08c: rdata={7'b0,{2{MAX_GEN>=4}},17'b0,rate_mask(MAX_GEN[2:0]),1'b0};
            12'h090: rdata={link_status2,link_ctl2[15:10],tx_margin,link_ctl2[6:0]};
            // The extended capability chain terminates at the last supported generation.
            12'h100: rdata={MAX_GEN>=3 ? 12'h120 : 12'h000,4'h1,16'h0025};
            12'h104: rdata=32'h80000001;
            12'h108: rdata={feature_valid,8'd0,remote_features};
            12'h120: if (MAX_GEN>=3) rdata={MAX_GEN>=4 ? 12'h160 : 12'h000,4'h1,16'h0019};
            12'h124: if (MAX_GEN>=3) rdata={30'b0,eq_irq_enable,eq_command};
            12'h128: if (MAX_GEN>=3) rdata=32'(lane_status);
            12'h160: if (MAX_GEN>=4) rdata={MAX_GEN==5 ? 12'h1a0 : 12'h1e0,4'h1,16'h0026};
            12'h16c: if (MAX_GEN>=4) rdata={27'b0,eq_requests[1],eq_status[7:4]};
            12'h170: if (MAX_GEN>=4) rdata=32'(local_parity);
            12'h174: if (MAX_GEN>=4) rdata=32'(first_parity);
            12'h178: if (MAX_GEN>=4) rdata=32'(second_parity);
            12'h1a0: if (MAX_GEN==5) rdata=32'h1e01002a;
            12'h1a4: if (MAX_GEN==5) rdata=32'h00000101;
            12'h1a8: if (MAX_GEN==5) rdata={31'b0,disable_bypass};
            12'h1ac: if (MAX_GEN==5)
                rdata={21'b0,enhanced_rx==2,REQUEST_PRECODE,link_up && tx_precode,
                       enhanced_rx,1'b0,eq_requests[2],eq_status[11:8]};
            12'h1e0: if (MAX_GEN>=4) rdata=32'h00010027;
            12'h1e4: if (MAX_GEN>=4) rdata={15'b0,dl_active && gen>=4,16'b0};
            default: begin
                if (MAX_GEN>=3 && offset>=12'h12c && offset<12'h14c)
                    rdata=32'(entry3>>(8*(offset-12'h12c)));
                if (MAX_GEN>=4 && offset[11:4]==8'h18) rdata=32'(entry4>>(32*offset[3:2]));
                if (MAX_GEN>=5 && offset[11:4]==8'h1c) rdata=32'(entry5>>(32*offset[3:2]));
                if (MAX_GEN>=4 && offset>=12'h1e8 && offset<12'h228)
                    rdata=32'(margin>>(8*(offset-12'h1e8)));
            end
        endcase
    end

    // These diagnostic registers are RW1CS. A link loss or Hot Reset
    // must leave the affected physical lane numbers available to software.
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            lane_status<=0; local_parity<=0; first_parity<=0; second_parity<=0; saved_requests<=0;
            eq_phase_q<=0;
        end
        else begin
            eq_phase_q<=first_phase;
            saved_requests<=(eq_requests & ~clear_request) | eq_event;
            lane_status<=(lane_status & ~(offset==12'h128 ? clear_bits[LANES-1:0] : '0)) |
                         lane_error | (gen==3 ? parity_error : '0);
            local_parity<=(local_parity & ~(offset==12'h170 ? clear_bits[LANES-1:0] : '0)) |
                          (gen>=4 ? parity_error : '0);
            first_parity<=(first_parity & ~(offset==12'h174 ? clear_bits[LANES-1:0] : '0)) |
                          (gen>=4 ? first_parity_error : '0);
            second_parity<=(second_parity & ~(offset==12'h178 ? clear_bits[LANES-1:0] : '0)) |
                           (gen>=4 ? second_parity_error : '0);
        end
    end

    // Sticky Link Control 2 selections survive an in-band Hot Reset.
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            poll_config_q<=0;
            link_ctl2<=16'(MAX_GEN) | (ROOT_PORT && MAX_GEN>1 ? 16'h40 : 16'h0);
            disable_bypass<=0;
        end
        else begin
            poll_config_q<=state==POLL_CONFIG;
            if (clear_tx_margin) link_ctl2[9:7]<=0;
            if (write && offset==12'h1a8 && MAX_GEN==5) disable_bypass<=merged[0];
            if (write && offset==12'h090) begin
                link_ctl2[15:7]<=merged[15:7];
                link_ctl2[5:4]<=merged[5:4];
                if (merged[3:0]>=1 && merged[3:0]<=4'(MAX_GEN)) link_ctl2[3:0]<=merged[3:0];
            end
            if (!ROOT_PORT && state==POLL_DRAIN) link_ctl2[4]<=0;
        end
    end

    always_ff @(posedge clk) begin
        if (!rst_n || hot_reset) begin
            bdf<=ROOT_PORT ? ROOT_ID : 0;
            command<=0; bar0<=0; interrupt_line<=0; cache_line_size<=0; d3hot<=0; timeout_disable<=0;
            primary_bus<=0; secondary_bus<=0; subordinate_bus<=0; bridge_reset<=0; bridge_parity<=0;
            bridge_serr<=0; primary_serr<=0; isa_enable<=0; pme_enable<=0;
            io_base<=32'h0000f000; io_limit<=32'h00000fff;
            mem_window<=32'h0000fff0; pref_window<=32'h0001fff1;
            pref_upper_base<=0; pref_upper_limit<=0;
            dev_ctl<=16'h2810; dev_status<=0; root_control<=0;
            pci_status<=0; pme_status<=0; pme_pending<=0; pme_source<=0; next_pme<=0;
            link_ctl<=ROOT_PORT ? 16'h0008 : 0;
            retrain<=0; retrain_busy<=0; perform_eq<=0; eq_irq_enable<=0;
            was_l0<=0; bandwidth<=0;
            active_q<=0; active_changed<=0; notify_change<=0;
            msi_enable<=0; msi_address<=0; msi_data<=0;
            margin_control<={LANES{16'h9c38}};
        end else begin
            was_l0<=state==L0;
            if (write_eq) {eq_irq_enable,perform_eq}<=wdata[1:0];
            else if (|clear_eq) perform_eq<=0;
            pci_status<=(pci_status & ~(offset==(ROOT_PORT ? 12'h01c : 12'h004) ?
                        clear_bits[31:16] : 16'b0)) | pci_events;
            if (ROOT_PORT) begin
                if (serr_enable && |root_messages[2:1]) primary_serr<=1;
                else if (offset==12'h004 && clear_bits[30]) primary_serr<=0;
                active_q<=dl_active;
                if (dl_active!=active_q) active_changed<=1;
                else if (clear_change) active_changed<=0;
                // 5.3.3.3.1. Accept and discard overflow PMEs without
                // blocking Posted traffic or a following PMCSR Completion.
                if (clear_pme) begin
                    pme_status<=pme_pending || pme;
                    pme_pending<=pme_pending && pme;
                    if (pme_pending) pme_source<=next_pme;
                    else if (pme) pme_source<=pme_id;
                    if (pme) next_pme<=pme_id;
                end else if (pme && !pme_pending) begin
                    if (pme_status) begin next_pme<=pme_id; pme_pending<=1; end
                    else begin pme_source<=pme_id; pme_status<=1; end
                end
            end
            if (!dl_active) margin_control<={LANES{16'h9c38}};
            dev_ctl[7:5]<=next_mps;
            dev_status<=(dev_status & ~(offset==12'h068 ? clear_bits[19:16] : 4'h0)) | errors;
            // Base 5.0 7.5.3.7-8. A write during training is serviced
            // by that training. Report completion on return to L0.
            if (pm_handshake || state==L2_IDLE) retrain<=0;
            else if ((ask_retrain && !training) || (pm_pending && state==L1_ENTRY)) retrain<=1;
            else if (state==L0 || (retrain_busy && !dl_up)) retrain<=0;
            if (state==L2_IDLE) retrain_busy<=0;
            else if (ask_retrain) retrain_busy<=dl_up;
            else if (trained || !dl_up) retrain_busy<=0;
            if (BW) bandwidth<=(link_bw & ~clear_bandwidth) | (dl_up ? bw_event : 2'b0);
            if (write) begin
                if (!ROOT_PORT) bdf<={target_id[15:3],3'b000};
                case (offset)
                    12'h004: command<=merged[15:0] & cmd_mask;
                    12'h00c: cache_line_size<=merged[7:0];
                    12'h010: if (!ROOT_PORT) bar0[31:0]<=merged & BAR_MASK[31:0];
                    12'h014: if (!ROOT_PORT) bar0[63:32]<=merged;
                    12'h018: if (ROOT_PORT) {subordinate_bus,secondary_bus,primary_bus}<=merged[23:0];
                    12'h01c: if (ROOT_PORT) begin
                        io_base[15:12]<=merged[7:4]; io_limit[15:12]<=merged[15:12];
                    end
                    12'h020: if (ROOT_PORT) mem_window<=merged & 32'hfff0fff0;
                    12'h024: if (ROOT_PORT) pref_window<=(merged & 32'hfff0fff0) | 32'h00010001;
                    12'h028: if (ROOT_PORT) pref_upper_base<=merged;
                    12'h02c: if (ROOT_PORT) pref_upper_limit<=merged;
                    12'h030: if (ROOT_PORT) {io_limit[31:16],io_base[31:16]}<=merged;
                    12'h03c: begin
                        interrupt_line<=merged[7:0];
                        if (ROOT_PORT) begin
                            bridge_reset<=merged[22];
                            {isa_enable,bridge_serr,bridge_parity}<=merged[18:16];
                        end
                    end
                    12'h044: begin
                        if (merged[1:0]==0 || merged[1:0]==3) d3hot<=merged[0];
                        if (ROOT_PORT) pme_enable<=merged[8];
                    end
                    12'h050: msi_enable<=merged[16];
                    12'h054: msi_address[31:0]<={merged[31:2],2'b0};
                    12'h058: msi_address[63:32]<=merged;
                    12'h05c: msi_data<=merged[15:0];
                    12'h068: begin
                        dev_ctl[4:0]<=merged[4:0];
                        dev_ctl[11]<=merged[11];
                        if (merged[14:12]<=5) dev_ctl[14:12]<=merged[14:12];
                    end
                    12'h070: link_ctl<=(merged[15:0] & lnk_mask) | (ROOT_PORT ? 16'h0008 : 16'h0000);
                    12'h07c: if (ROOT_PORT) root_control<=merged[3:0];
                    12'h078: if (ROOT_PORT) notify_change<=merged[12];
                    12'h088: if (!ROOT_PORT) timeout_disable<=merged[4];
                    default: if (MAX_GEN>=4 && dl_active && (gen>=4 || clear_margin))
                        for (int i=0;i<LANES;i++)
                            if (offset==12'h1e8+12'(4*i)) margin_control[16*i+:16]<=merged[15:0] & 16'hff7f;
                endcase
            end
        end
    end
endmodule
