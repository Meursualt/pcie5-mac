// The requester must always have space for the worst legal split.
// Availability of a Tag alone is insufficient when the client stalls.
module proof_requester #(
    parameter bit ROOT_PORT=0,
    parameter int TAGS=8
) (
    input logic clk, rst_n, tick_us, dl_active, dl_up, timeout_disable,
    input logic [15:0] bdf, req_target,
    input logic bus_master, memory_enable, io_enable, isa_enable, d3hot,
    input logic [2:0] mps, mrrs, req_op,
    input logic [7:0] secondary_bus, subordinate_bus,
    input logic [31:0] io_base, io_limit, mem_window, pref_window, pref_upper_base, pref_upper_limit,
    input logic req_valid, rsp_ready, cpl_valid,
    input logic [1:0] tx_ready,
    input logic [63:0] req_addr,
    input logic [10:0] req_len, cpl_len,
    input logic [3:0] req_first_be, req_last_be,
    input logic [1183:0] cpl
);
    import pcie_tlp_pkg::*;
    wire req_ready, req_error, rsp_valid;
    wire [1:0] tx_valid;
    pcie_requester #(.ROOT_PORT(ROOT_PORT),.TAGS(TAGS),.CPL_DEPTH(64)) dut(
        .*,.req_cookie(16'd0),.req_data(1024'd0),.rsp_cookie(),.rsp_status(),.rsp_len(),
        .rsp_byte_count(),.rsp_lower(),.rsp_last(),.rsp_poisoned(),.rsp_data(),
        .tx_tlp(),.tx_len(),.cpl_ready(),.transactions_pending(),.unexpected_cpl(),
        .malformed_cpl(),.cpl_timeout());

    // A priority scan is the reference for the three parallel selectors.
    localparam int A=$clog2(TAGS);
    function automatic logic [A-1:0] lowest(input logic [TAGS-1:0] mask);
        lowest=0;
        for (int i=TAGS-1;i>=0;i--) if (mask[i]) lowest=A'(i);
    endfunction

    // Count touched RCB regions directly from the first and last DW.
    localparam int SHIFT=ROOT_PORT ? 7 : 6;
    wire [12:0] last_byte={1'b0,req_addr[11:0]}+{req_len,2'b00}-1'b1;
    wire [6:0] blocks=7'((last_byte>>SHIFT)-(req_addr[11:0]>>SHIFT)+1);
    wire [7:0] occupancy={1'b0,dut.queued}+{1'b0,dut.reserved};
    wire consume=rsp_ready && rsp_valid;
    wire issue=req_valid && req_ready && !req_error && req_op!=MWR && dl_up;
    logic started=0;
    always_ff @(posedge clk) started<=1;
    // prefix[i] tracks reservations for Tags below i. Prove conservation
    // at every boundary, using the hardware's actual total at the far end.
    wire [6:0] prefix[0:TAGS];
    assign prefix[0]=0;
    assign prefix[TAGS]=dut.reserved;
    for (genvar i=1;i<TAGS;i++) begin : ledger
        logic [6:0] count;
        wire [6:0] add=issue && dut.free_id<i ? (req_op==MRD ? blocks : 1) : 0;
        wire [6:0] sub=dut.push && dut.finish_id<i ?
                       (dut.retire ? 7'(dut.slots[dut.finish_id]) : 1) : 0;
        always_ff @(posedge clk)
            if (!rst_n || (!ROOT_PORT && !dl_up)) count<=0;
            else count<=count+add-sub;
        assign prefix[i]=count;
    end
    for (genvar i=0;i<TAGS;i++) begin : reservation
        wire [7:0] cost=dut.busy[i] ? 8'(dut.slots[i]) : 0;
        always_comb if (started) begin
            assert({1'b0,prefix[i+1]}=={1'b0,prefix[i]}+cost);
            assert(!dut.busy[i] || cost!=0);
        end
    end
    always_comb begin
        if (!started) assume(!rst_n);
        assume(!dl_active || dl_up);
        if (started) begin
            assert(dut.free_id==lowest(~dut.busy));
            assert(dut.retry_id==lowest(dut.retry & ~dut.expired));
            assert(dut.timeout_id==lowest(dut.expired));
            assert(occupancy<=64);
            assert(dut.wp==dut.rp+dut.queued[5:0]);
            assert((dut.retry & ~dut.busy)==0);
            assert(!dut.enqueue || consume || dut.queued<64);
            assert(!(dut.local_ur && dut.push));
            assert(dut.allocate==issue);
            if (issue) begin
                assert(tx_valid[1] && tx_ready[1] && !dut.busy[dut.free_id]);
                assert(dut.need==(req_op==MRD ? blocks : 1));
                assert(occupancy+dut.need<=8'd64+consume);
            end
            if (dut.push) begin
                assert(dut.busy[dut.finish_id]);
                if (!dut.retire) assert(dut.slots[dut.finish_id]>1);
            end
        end
    end
endmodule
