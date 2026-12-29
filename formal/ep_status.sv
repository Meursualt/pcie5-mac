// EP configuration and status at the physical / data link boundary.
// Compare with actual Type 0 reads and writes to Device Status and
// Lane Error Status. The error input is a single-lane Receiver Error.
module proof_ep_status (
    input logic clk, rst_n, link_up, initialized, active, fault,
    input logic [5:0] state,
    input logic offer, wr, lane, req_valid, irq_valid,
    input logic [3:0] be,
    input logic [31:0] wdata,
    input logic [2:0] tx_ready
);
    import pcie_pkg::*;
    import pcie_tlp_pkg::*;
    wire dl_up=link_up && initialized;
    wire dl_active=dl_up && active;
    wire [127:0] header=request_header(wr ? CFG_WR : CFG_RD,lane ? 64'h128 : 64'h68,
                                      16'h2100,16'h0008,0,0,1,be,0);
    wire [2:0] tx_valid, rx_ready;
    localparam int C_BASE=2*1184;
    wire [3551:0] tx_tlp;
    wire [15:0] bdf;
    wire req_ready, irq_ready;
    pcie_tl #(.ROOT_PORT(0),.LANES(1),.TAGS(2)) dut(
        .clk,.rst_n,.tick_us('0),.cpl_tick_us('0),.link_up,.dl_up,.dl_active,.outstanding('0),.aspm_reject('0),.rx_np_upstream(1'b0),.rx_cpl_prior('0),.rx_cpl_level('0),
        .state,.gen(3'd1),.link_width(5'd1),.tx_precode('0),.feature_valid('0),
        .eq_status('0),.eq_event('0),.enhanced_rx('0),.bw_event('0),.gen2_deemphasis('0),
        .retimers('0),.remote_features('0),.lane_error(fault),.parity_error('0),.first_parity_error('0),
        .second_parity_error('0),.trained_presets('0),.margin_status('0),.correctable({1'b0,fault}),.fatal_error('0),
        .tx_valid,.tx_ready,.tx_tlp,.rx_ready,.bdf,.rx_posted_cfg('0),.old_post('0),
        .rx_tlp_valid({1'b0,offer,1'b0}),.rx_tlp({1184'd0,1056'd0,wdata,header[95:0],1184'd0}),
        .rx_dwords({11'd0,wr ? 11'd4 : 11'd3,11'd0}),.csr_write('0),.csr_addr('0),.csr_be('0),
        .csr_wdata('0),.req_valid,.req_ready,.req_op(MWR),.req_addr('0),.req_len(11'd1),.req_data('0),
        .req_first_be(4'hf),.req_last_be('0),.req_cookie('0),.req_target('0),.rsp_ready('1),.mem_p_ready('1),
        .mem_np_ready('1),.mem_rsp_valid('0),.mem_rdata('0),.mem_abort('0),.irq_valid,.irq_ready,.turn_off('0));

    wire access=offer && rx_ready[1];
    wire clear_device=access && wr && !lane && be[2] && wdata[16];
    wire clear_lane=access && wr && lane && be[0] && wdata[0];
    logic started=0, receiver, sticky, captured, readback, read_lane, expected;
    logic boot_error, passed_phy;
    logic training;
    always_comb case (state)
        CFG_WIDTH_START,CFG_WIDTH_ACCEPT,CFG_LANE_WAIT,CFG_LANE_ACCEPT,
        CFG_COMPLETE,CFG_IDLE: training=1;
        default: training=0;
    endcase
    always_ff @(posedge clk) begin
        started<=1;
        if (!rst_n || (!link_up && !training)) begin
            receiver<=0; captured<=0; boot_error<=0; passed_phy<=0;
        end else begin
            receiver<=fault || (receiver && !clear_device);
            if (access && wr) captured<=1;
            if (fault || clear_device) begin
                boot_error<=!link_up && fault;
                passed_phy<=0;
            end else if (boot_error && link_up && !dl_up) passed_phy<=1;
        end
        if (!rst_n) sticky<=0;
        else sticky<=fault || (sticky && !clear_lane);
        if (!rst_n || !dl_up) readback<=0;
        else if (access) begin
            readback<=!wr;
            read_lane<=lane;
            expected<=lane ? sticky : receiver;
        end else if (tx_ready[2]) readback<=0;
    end
    always_comb begin
        if (!started) assume(!rst_n);
        if (started && rst_n) begin
            // The instantiated EP has a 128-byte maximum even after
            // arbitrary byte-enabled writes to Device Control.
            assert(dut.mps==0);
            assert(dut.registers.dev_status[0]==receiver && dut.registers.lane_status==sticky);
            assert(bdf==(captured ? 16'h2100 : 0));
            if (!dl_up) assert(!(req_ready || irq_ready || |tx_valid || |rx_ready));
            if (readback && dl_up) begin
                assert(tx_valid[2] && !rx_ready[1]);
                assert(tx_tlp[C_BASE+:8]==CPLD);
                assert((read_lane ? tx_tlp[C_BASE+96] : tx_tlp[C_BASE+112])==expected);
                cover(passed_phy && !read_lane && expected && !fault);
                cover(read_lane && expected && !receiver);
            end
            cover(clear_device && receiver && fault);
            cover(clear_lane && sticky && !fault);
        end
    end
endmodule
