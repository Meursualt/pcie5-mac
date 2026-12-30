// Hold 64 results, then keep the FIFO full across two wraps. Slot 0
// sees a full payload, a poisoned DW with a digest, then a data-less CA.
module tb_rsp_roll #(parameter bit ROOT=1, parameter int MAX_PAYLOAD=4096);
    import pcie_tlp_pkg::*;
    localparam int W=8*MAX_PAYLOAD, T=W+160, DW=MAX_PAYLOAD/4;
    localparam logic [2:0] MPS=$clog2(MAX_PAYLOAD/128);
    localparam logic [15:0] EP=16'h0200;
    bit clk, rst_n, req_valid, rsp_ready, cpl_valid, started;
    bit [15:0] req_cookie, req_target;
    bit [63:0] req_addr;
    bit [2:0] req_op;
    bit [10:0] req_len, cpl_len;
    bit [T-1:0] cpl;
    bit [W-1:0] page;
    wire req_ready, req_error, rsp_valid, rsp_last, rsp_poisoned, cpl_ready;
    wire transactions_pending, unexpected_cpl, malformed_cpl, cpl_timeout;
    wire [15:0] rsp_cookie;
    wire [2:0] rsp_status;
    wire [10:0] rsp_len;
    wire [12:0] rsp_byte_count;
    wire [6:0] rsp_lower;
    wire [W-1:0] rsp_data;
    wire [1:0] tx_valid;
    wire [2*T-1:0] tx_tlp;
    always #5 clk=!clk;
    pcie_requester #(.ROOT_PORT(ROOT),.MAX_PAYLOAD(MAX_PAYLOAD),.TAGS(2),.CPL_DEPTH(64)) dut(
        .clk,.rst_n,.dl_active(rst_n),.dl_up(rst_n),.tick_us(1'b0),.cpl_tick_us(1'b0),
        .bdf(ROOT ? 16'd0 : EP),.bus_master(1'b1),.memory_enable(1'b1),.d3hot(1'b0),
        .timeout_disable(1'b0),.rcb_128(1'b0),.mps(MPS),.mrrs(MPS),
        .secondary_bus(8'd2),.subordinate_bus(8'd2),.mem_window(32'h80008000),
        .req_valid,.req_ready,.req_error,.req_op,.req_target,.req_cookie,.req_addr,.req_len,
        .req_first_be(4'hf),.req_last_be(req_len==1 ? 4'h0 : 4'hf),.req_data({W{1'b0}}),
        .rsp_valid,.rsp_ready,.rsp_cookie,.rsp_status,.rsp_last,.rsp_len,.rsp_byte_count,
        .rsp_lower,.rsp_poisoned,.rsp_data,.tx_valid,.tx_ready(2'b11),.tx_tlp,
        .cpl_valid,.cpl_ready,.cpl,.cpl_len,.cpl_oversize(1'b0),.rx_cpl_level(7'd0),
        .rx_cpl_prior(4'd0),.rx_post_pop(1'b0),.transactions_pending,.unexpected_cpl,.malformed_cpl,.cpl_timeout);

    int head=0;
    // Compare all bits on every stalled cycle as well as on the pop edge.
    always @(posedge clk) if (started) begin
        logic [W-1:0] expected;
        logic [6:0] lower;
        logic [2:0] status;
        expected=0;
        if (head==0) expected=page;
        else if (head<128) expected[31:0]=32'h8ed00000+head;
        else if (ROOT && head>=129) expected[31:0]=32'hffffffff;
        lower=(head==0 || (ROOT && head>=129)) ? 0 : 7'(60+4*head);
        status=head<128 ? SC : head==129 ? UR : CA;
        if (rsp_valid!==1 || rsp_cookie!==16'ha500+head || rsp_status!==status || rsp_last!==1 ||
            rsp_len!==(head==0 ? DW : head<128 ? 1 : 0) || rsp_lower!==lower ||
            rsp_byte_count!==(head==0 ? MAX_PAYLOAD : 4) || rsp_poisoned!==(head==64) ||
            rsp_data!==expected) $fatal(1,"response %0d",head);
        if (rsp_ready) head++;
    end

    task automatic reply(input int key, input logic [63:0] header);
        logic [31:0] crc;
        logic [2:0] status;
        status=key==129 ? UR : key>=128 ? CA : SC;
        cpl='1; // Unused input DWs must not escape into the response.
        cpl[95:0]=completion_header(header,ROOT ? EP : 0,status,status==SC ? req_len : 0,
                                    4*req_len,req_addr[6:0]);
        cpl_len=3+(status==SC ? req_len : 0);
        if (key==0) cpl[96+:W]=page;
        else if (status==SC) cpl[127:96]=32'h8ed00000+key;
        if (key==64) begin
            cpl[23:22]=2'b11; // TD and EP. Set Type[0] for the ECRC calculation.
            crc=pcie_dl_pkg::crc_byte('1,cpl[7:0] | 8'h01);
            for (int i=1;i<16;i++) crc=pcie_dl_pkg::crc_byte(crc,cpl[8*i+:8]);
            cpl[159:128]=~crc; cpl_len=5;
        end
        cpl_valid=1;
        @(posedge clk);
        if ({cpl_ready,unexpected_cpl,malformed_cpl,cpl_timeout}!==4'b1000) $fatal(1,"Cpl %0d",key);
        @(negedge clk); cpl_valid=0; started=1;
    endtask

    initial begin
        logic [63:0] header;
        bit absent;
        for (int i=0;i<DW;i++) page[32*i+:32]=32'hf1010000+i;
        repeat(3) @(negedge clk); rst_n=1;
        for (int i=0;i<131;i++) begin
            absent=ROOT && i==129;
            req_valid=1; req_cookie='ha500+i; req_len=i==0 ? DW : 1;
            req_op=ROOT && i>=129 ? CFG_RD : MRD;
            req_addr=req_op==CFG_RD ? 0 : i==0 ? 64'h80000000 : 64'h8000103c+4*i;
            req_target=absent ? 16'h0208 : EP;
            // On a local UR the inactive Completion bus can still hold a full packet.
            if (absent) cpl[95:0]=completion_header(0,EP,SC,DW,MAX_PAYLOAD,0);
            if (i>=64) begin
                @(posedge clk);
                if ({req_ready,req_error,tx_valid}!==4'b0000) $fatal(1,"full FIFO accepted %0d",i);
                @(negedge clk); rsp_ready=1;
            end
            @(posedge clk);
            if ({req_ready,req_error,tx_valid}!==(absent ? 4'b1000 : 4'b1010)) $fatal(1,"admission %0d",i);
            header=tx_tlp[T+:64];
            @(negedge clk); req_valid=0; rsp_ready=0;
            if (!absent) reply(i,header);
        end
        rsp_ready=1;
        repeat(64) @(negedge clk);
        if ({rsp_valid,transactions_pending}!==2'b00 || head!=131) $fatal(1,"FIFO drain");
        $display("PASS ROOT=%b MAX_PAYLOAD=%0d: two wraps, 131 full-width responses",ROOT,MAX_PAYLOAD);
        $finish;
    end
endmodule
