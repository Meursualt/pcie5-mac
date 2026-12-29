// One configuration access at a time. The bridge window can change
// every cycle, including while the retry or its local UR is stalled.
module proof_cfg_route (
    input logic clk, wr, ready, crs, rsp_ready, retry_active,
    input logic [7:0] secondary_bus, subordinate_bus,
    input logic [15:0] req_target
);
    import pcie_tlp_pkg::*;
    localparam logic [1:0] ISSUE=0, WAIT_CRS=1, RETRY=2, REPLY=3;
    logic rst_n=0;
    always_ff @(posedge clk) rst_n<=1;
    logic [1:0] phase;
    logic [15:0] saved;
    logic saved_write, last_type;
    wire [15:0] target=phase==ISSUE ? req_target : saved;
    wire [7:0] bus_num=target[15:8];
    wire type1=bus_num!=secondary_bus;
    wire inside_window=secondary_bus!=0 && secondary_bus<=bus_num && bus_num<=subordinate_bus;
    wire route=inside_window && (type1 || target[7:3]==0);
    wire active=phase!=RETRY || retry_active;
    wire [1:0] tx_valid;
    wire [2367:0] tx_tlp;
    wire [95:0] header=tx_tlp[1184+:96];
    wire req_ready, req_error, rsp_valid, rsp_last, cpl_ready;
    wire [15:0] rsp_cookie;
    wire [2:0] rsp_status;
    wire [10:0] rsp_len;
    wire [95:0] reply=completion_header(0,saved,CRS,0,4,0);
    pcie_requester #(.ROOT_PORT(1),.TAGS(2),.CPL_DEPTH(32)) dut(
        .clk,.rst_n,.tick_us('0),.cpl_tick_us('0),.dl_active(active),.dl_up('1),.bdf('0),
        .bus_master('0),.memory_enable('0),.io_enable('0),.isa_enable('0),.d3hot('0),
        .timeout_disable('1),.rcb_128('1),.mps('0),.mrrs('0),.secondary_bus,.subordinate_bus,
        .io_base('0),.io_limit('0),.mem_window('0),.pref_window('0),.pref_upper_base('0),.pref_upper_limit('0),
        .req_valid(phase==ISSUE),.req_op(wr ? CFG_WR : CFG_RD),.req_addr(64'habc),
        .req_target,.req_cookie(req_target),.req_len(11'd1),.req_first_be(4'h5),.req_last_be('0),.req_data('0),
        .req_ready,.req_error,.rsp_valid,.rsp_ready,.rsp_cookie,.rsp_status,.rsp_len,.rsp_last,
        .tx_valid,.tx_ready({phase==ISSUE || ready,1'b0}),.tx_tlp,
        .cpl_valid(phase==WAIT_CRS && crs),.rx_cpl_level('0),.rx_cpl_prior('0),.rx_post_pop('0),
        .cpl_ready,.cpl(1184'(reply)),.cpl_len(11'd3));

    // The original destination survives a changing host offer. A changed
    // Type takes one idle cycle before a retry can be presented again.
    logic stalled, switched, denied, missing;
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            stalled<=0; switched<=0; denied<=0; missing<=0;
        end else begin
            stalled<=phase==RETRY && tx_valid[1] && !ready;
            switched<=stalled && !active && route && last_type!=type1;
            denied<=stalled && secondary_bus!=0 && secondary_bus<=subordinate_bus && subordinate_bus<bus_num;
            missing<=stalled && inside_window && !type1 && target[7:3]!=0;
        end
        if (!rst_n) phase<=ISSUE;
        else case (phase)
            ISSUE: if (inside_window) begin
                saved<=req_target;
                saved_write<=wr;
                last_type<=type1;
                phase<=route ? WAIT_CRS : REPLY;
            end
            WAIT_CRS: if (crs) phase<=RETRY;
            RETRY: begin
                last_type<=type1;
                if (!route) phase<=REPLY;
                else if (last_type==type1 && active && ready) phase<=WAIT_CRS;
            end
            REPLY: if (rsp_ready) phase<=ISSUE;
        endcase
    end
    wire live=phase==WAIT_CRS || phase==RETRY;
    always_comb if (rst_n) begin
        if (phase==ISSUE) assert(req_ready && req_error==!inside_window);
        if (phase==WAIT_CRS) assert(cpl_ready);
        assert(tx_valid[1]==(active && route && (phase==ISSUE || (phase==RETRY && last_type==type1))));
        if (tx_valid[1]) begin
            assert({header[71:64],header[79:72]}==target);
            assert(header[7:0]=={1'b0,phase==ISSUE ? wr : saved_write,5'b00010,type1});
        end
        assert(rsp_valid==(phase==REPLY));
        if (rsp_valid) assert(rsp_status==UR && rsp_cookie==saved && rsp_last && rsp_len==0);
        cover(switched && phase==RETRY && tx_valid[1] && ready && !type1);
        cover(switched && phase==RETRY && tx_valid[1] && ready && type1);
        cover(denied && phase==REPLY && rsp_valid && rsp_ready);
        cover(missing && phase==REPLY && rsp_valid && rsp_ready);

        // Induction invariants for the one live Tag and its one result.
        assert(!dut.cancel_all && dut.held==0 && dut.busy==2'(live) && dut.retry==2'(phase==RETRY));
        assert(dut.reserved==6'(live) && dut.queued==6'(phase==REPLY));
        assert(dut.wp==dut.rp+5'(phase==REPLY));
        if (live) begin
            assert(dut.cookie[0]==saved && dut.slots[0]==1 && dut.ahead[0]==0);
            assert(dut.op[0]==(saved_write ? CFG_WR : CFG_RD) && dut.source[0]==0);
            assert(dut.lower[0]==0 && dut.bytes_left[0]==4);
            assert({dut.cfg_packet[0][71:64],dut.cfg_packet[0][79:72]}==saved);
            assert(dut.cfg_packet[0][7:0]=={1'b0,saved_write,5'b00010,last_type});
        end
    end
endmodule
