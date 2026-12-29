// Endpoint arbitration at the TL/DL interface. The configuration and
// message queue can start in any state. Check one-step priority, then
// compare DMA byte enables to the cases in Base 5.0 section 2.2.5.
module proof_posted (
    input logic clk, rst_n, dl_up, dl_active, outstanding, irq_valid, req_valid,
    input logic [2:0] tx_ready, req_op,
    input logic [63:0] req_addr,
    input logic [10:0] req_len,
    input logic [3:0] req_first_be, req_last_be,
    input logic [1023:0] req_data,
    input logic [1:0] correctable, fatal_error
);
    import pcie_tlp_pkg::*;
    wire [2:0] tx_valid;
    wire [3551:0] tx_tlp;
    wire [32:0] tx_dwords;
    wire req_ready, req_error, irq_ready;
    pcie_tl #(.ROOT_PORT(0),.LANES(1),.TAGS(2)) dut(
        .clk,.rst_n,.tick_us('0),.cpl_tick_us('0),.link_up(dl_up),.dl_up,.dl_active,.outstanding,.aspm_reject('0),.rx_np_upstream(1'b0),.rx_cpl_prior('0),.rx_cpl_level('0),
        .state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd1),.tx_precode('0),.feature_valid('0),
        .eq_status('0),.eq_event('0),.enhanced_rx('0),.bw_event('0),.gen2_deemphasis('0),
        .retimers('0),.remote_features('0),.lane_error('0),.parity_error('0),.first_parity_error('0),
        .second_parity_error('0),.trained_presets('0),.margin_status('0),.correctable,.rejected_poison(2'b0),.fatal_error,
        .tx_valid,.tx_ready,.tx_tlp,.tx_dwords,.rx_posted_cfg('0),.old_post('0),
        .rx_oversize('0),.rx_tlp_valid('0),.rx_tlp('0),.rx_dwords('0),.csr_write('0),.csr_addr('0),.csr_be('0),
        .csr_wdata('0),.req_valid,.req_ready,.req_error,.req_op,.req_addr,.req_len,.req_data,
        .req_first_be,.req_last_be,.req_cookie('0),.req_target('0),.rsp_ready('1),.mem_p_ready('1),
        .mem_np_ready('1),.mem_rsp_valid('0),.mem_rdata('0),.mem_abort('0),.irq_valid,.irq_ready,.turn_off('0));

    // Allowed masks for the first and last DW of a contiguous transfer.
    localparam logic [15:0] FIRST=16'hd100, LAST=16'h808a;
    wire masks=req_len==1 ? req_last_be==0 :
               req_len==2 && !req_addr[2] ? |req_first_be && |req_last_be :
               FIRST[req_first_be] && LAST[req_last_be];
    wire legal=masks && dut.bus_master && req_addr[1:0]==0 && req_len>=1 && req_len<=32 &&
               12'(req_addr[11:2])+12'(req_len)<=1024;
    wire offered=req_valid && !dut.turn_off_seen && req_op==MWR;
    wire dma=offered && legal;
    wire enabled=dut.bus_master && dut.msi_enable && !dut.turn_off_seen;
    wire interrupt=irq_valid && enabled;
    wire message=dut.send_msg;
    wire choose_msi=!message && interrupt && (!dma || dut.irq_turn);
    wire choose_dma=!message && dma && !choose_msi;
    wire ready=tx_ready[0];
    wire [63:0] address=address_of(tx_tlp[127:0]);
    wire [1023:0] payload=tx_tlp[5] ? tx_tlp[128+:1024] : tx_tlp[96+:1024];
    wire check=rst_n && dl_up && dl_active && dut.mps==0;
    logic verify_turn=0, next_turn;
    always_ff @(posedge clk) begin
        verify_turn<=check;
        if (message) next_turn<=dut.irq_turn;
        else if (choose_msi) next_turn<=!ready;
        else next_turn<=choose_dma && ready;
    end
    always_comb begin
        if (verify_turn) assert(dut.irq_turn==next_turn);
        if (check) begin
            assert(tx_valid[0]==(message || dma || interrupt));
            assert(irq_ready==(!message && enabled && (!dma || dut.irq_turn) && ready));
            if (offered) begin
                assert(req_ready==(!legal || (choose_dma && ready)));
                assert(req_error==!legal);
            end
            if (message) assert(tx_dwords[10:0]==4 && tx_tlp[127:0]==dut.msg);
            if (choose_dma) begin
                assert(address==req_addr && payload==req_data);
                assert(tx_tlp[63:56]=={req_last_be,req_first_be});
                assert(tx_dwords[10:0]==req_len+(req_addr[63:32]==0 ? 3 : 4));
            end
            if (choose_msi) begin
                assert(address[63:2]==dut.msi_address[63:2] && payload[31:0]=={16'd0,dut.msi_data});
                assert(tx_tlp[63:56]==8'h0f && tx_dwords[10:0]==(dut.msi_address[63:32]==0 ? 4 : 5));
            end
            cover(ready && message && dma && interrupt);
            cover(ready && choose_msi && offered && req_error);
            cover(ready && choose_dma && interrupt && req_len==32);
            cover(!ready && choose_msi && dma);
        end
    end
endmodule
