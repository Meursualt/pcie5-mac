// Base 5.0 tables 7-58, 7-69, 7-78 and 7-81 through 7-83.
// Address each lane at a fixed bit position in a configuration DW.
module proof_config(
    input logic clk, rst_n, hot_reset, dl_active, write,
    input logic [2:0] gen,
    input logic [5:0] next_state,
    input logic [11:0] addr,
    input logic [3:0] be,
    input logic [31:0] wdata,
    input logic [239:0] presets,
    input logic [255:0] status
);
    wire [11:0] word_addr={addr[11:2],2'd0};
    logic started=0;
    always_ff @(posedge clk) started<=1;
    always_comb if (!started) assume(!rst_n);

    // Base 5.0 4.2.6.2.3 and 7.5.3.19. Predict the entry edge from
    // the next LTSSM state, independently of the DUT's delayed state.
    logic [5:0] state;
    logic [2:0] voltage;
    wire entering=state!=pcie_pkg::POLL_CONFIG && next_state==pcie_pkg::POLL_CONFIG;
    wire set_margin=write && word_addr==12'h090;
    logic entry_write=0, first_write=0;
    always_ff @(posedge clk) begin
        state<=rst_n ? next_state : pcie_pkg::DET_QUIET;
        if (!rst_n || entering) voltage<=0;
        else if (set_margin) begin
            if (be[0]) voltage[0]<=wdata[7];
            if (be[1]) voltage[2:1]<=wdata[9:8];
        end
        entry_write<=started && rst_n && entering && set_margin && &be[1:0] && &wdata[9:7];
        first_write<=entry_write && rst_n && set_margin && be==1 && wdata[7];
    end
    always_comb begin
        cover(entry_write && voltage==0);
        cover(first_write && state==pcie_pkg::POLL_CONFIG && voltage==1);
    end

    // One scoreboard per physical lane, irrespective of port role.
    logic [15:0] saved[0:15];
    wire access_ok=rst_n && !hot_reset && dl_active && gen>=4;
    for (genvar i=0;i<16;i++) always_ff @(posedge clk) begin
        if (!rst_n || hot_reset || !dl_active) saved[i]<=16'h9c38;
        else if (write && word_addr=='h1e8+4*i) begin
            if (gen>=4) begin
                if (be[0]) saved[i][7:0]<={1'b0,wdata[6:0]};
                if (be[1]) saved[i][15:8]<=wdata[15:8];
            end else if (be[1:0]==3 && wdata[6:0]=='h38 && wdata[15:8]=='h9c)
                saved[i]<=16'h9c38;
        end
    end
    wire last_write=access_ok && write && word_addr=='h224;
    logic low, both, withdrawn;
    always_ff @(posedge clk) begin
        low<=last_write && be==1;
        both<=low && last_write && be==2;
        withdrawn<=started && rst_n && !hot_reset && dl_active && gen==3 &&
                   saved[15]==16'h061a && write && word_addr=='h224;
    end

    for (genvar l=0;l<=4;l++) begin : width
        localparam int N=1<<l;
        for (genvar g=1;g<=5;g++) begin : speed
            for (genvar r=0;r<2;r++) begin : role
                wire [31:0] data;
                wire [2:0] tx_margin;
                wire [16*N-1:0] control;
                pcie_config #(.ROOT_PORT(r),.LANES(N),.MAX_GEN(g)) dut(
                    .clk,.rst_n,.hot_reset,.dl_active,.gen,.write,.addr,.be,.wdata,
                    .trained_presets(presets[15*N-1:0]),.margin_status(status[16*N-1:0]),
                    .margin_control(control),.rdata(data),
                    .target_id('0),.state,.link_width('0),.link_up('0),.dl_up('0),
                    .tx_precode('0),.eq_status('0),.eq_event('0),.enhanced_rx('0),
                    .bw_event('0),.gen2_deemphasis('0),.retimers('0),.lane_error('0),
                    .parity_error('0),.first_parity_error('0),.second_parity_error('0),
                    .feature_valid('0),.transactions_pending('0),.remote_features('0),
                    .errors('0),.rx_poison('0),.rx_poison_cpl('0),.signaled_ca('0),
                    .received_ca('0),.received_ur('0),.sent_serr('0),.pme('0),
                    .pme_id('0),.remote_errors('0),.report('0),.slot_power('0),
                    .system_error(),.legacy_irq(),.root_msi_write(),.bdf(),.bar0(),
                    .secondary_bus(),.subordinate_bus(),.io_base(),.io_limit(),.mem_window(),
                    .pref_window(),.pref_upper_base(),.pref_upper_limit(),.memory_enable(),.window_enable(),
                    .bus_master(),.io_enable(),.serr_enable(),.isa_enable(),.timeout_disable(),
                    .rcb_128(),.report_enable(),.mps(),.mrrs(),.target_speed(),.retrain(),
                    .link_disable(),.bridge_reset(),.extended_sync(),.d3hot(),.force_eq(),
                    .disable_bypass(),.enter_compliance(),.modified_compliance(),.compliance_sos(),
                    .compliance_preset(),.tx_margin,.select_deemphasis(),.auto_speed_disable(),
                    .msi_enable(),.msi_address(),.msi_data());

                always_comb if (started) begin
                    assert(tx_margin==voltage);
                    if (word_addr==12'h090) assert(data[9:7]==voltage);
                end
                wire ready=dl_active && gen>=4 && g>=4;
                always_comb if (word_addr==12'h1e4) assert(data=={15'd0,ready,16'd0});
                for (genvar i=0;i<16;i++) begin : lane
                    wire [14:0] p=presets[15*i+:15];
                    wire [15:0] eg3={1'b0,p[14:12],r ? 4'd4 : p[3:0],r ? 8'd4 : 8'd0};
                    wire [7:0] eg4=r ? 8'h44 : {p[7:4],4'd0};
                    wire [7:0] eg5=r ? 8'h44 : {p[11:8],4'd0};
                    always_comb begin
                        if (word_addr=='h12c+4*(i/2))
                            assert(data[(i%2)*16+:16]==(i<N && g>=3 ? eg3 : 0));
                        if (word_addr=='h180+4*(i/4))
                            assert(data[(i%4)*8+:8]==(i<N && g>=4 ? eg4 : 0));
                        if (word_addr=='h1c0+4*(i/4))
                            assert(data[(i%4)*8+:8]==(i<N && g>=5 ? eg5 : 0));
                    end
                    wire selected=word_addr=='h1e8+4*i;
                    if (i<N && g>=4) begin : margin
                        always_comb if (started) begin
                            assert(control[i*16+:16]==saved[i]);
                            assert(!control[i*16+7]);
                            if (selected) assert(data=={status[i*16+:16],saved[i]});
                            if (N==16 && g==5 && i==15) begin
                                cover(both && selected && !write && data[15:0]==16'ha512);
                                cover(withdrawn && selected && !write && gen==4 && data[15:0]==16'h9c38);
                            end
                        end
                    end else always_comb if (selected) assert(data==0);
                end
            end
        end
    end
endmodule
