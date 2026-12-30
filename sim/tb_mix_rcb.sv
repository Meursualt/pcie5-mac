// EP Link Control changes the reservation made at issue. The host RCB
// stays at 128 B throughout, including when the EP budgets for 64 B.
module tb_mix_rcb;
    import pcie_tlp_pkg::*;
    localparam int W=2048, T=W+160;
    localparam logic [15:0] EP=16'h0200;
    bit clk, rst_n, req_valid, grant, rsp_ready;
    bit [2:0] rx_tlp_valid;
    bit [3*T-1:0] rx_tlp;
    bit [32:0] rx_dwords;
    bit [10:0] req_len;
    bit [15:0] req_cookie;
    wire [63:0] req_addr=64'h8000003c+{req_cookie[1:0],12'd0};
    wire [2:0] tx_valid, rx_ready, rsp_status;
    wire [3*T-1:0] tx_tlp;
    wire [32:0] tx_dwords;
    wire [3:0] errors;
    wire req_ready, req_error, transactions_pending, rsp_valid, rsp_last, rsp_poisoned;
    wire [15:0] rsp_cookie;
    wire [10:0] rsp_len;
    wire [12:0] rsp_byte_count;
    wire [6:0] rsp_lower;
    wire [W-1:0] rsp_data;
    always #5 clk=!clk;
    pcie_tl #(.LANES(1),.MAX_PAYLOAD(256),.TAGS(4),.CPL_DEPTH(64)) ep(
        .clk,.rst_n,.tick_us(1'b0),.cpl_tick_us(1'b0),.link_up(rst_n),.dl_up(rst_n),.dl_active(rst_n),
        .state(pcie_pkg::L0),.gen(3'd5),.link_width(5'd1),.outstanding(1'b0),.aspm_reject(1'b0),
        .rx_tlp_valid,.rx_ready,.rx_tlp,.rx_dwords,.rx_oversize(2'b0),.old_post(1'b0),
        .rx_cpl_level(7'd0),.rx_cpl_prior(4'd0),.tx_valid,.tx_ready(3'b111),.tx_tlp,.tx_dwords,
        .req_valid,.req_ready,.req_error,.req_op(pcie_tlp_pkg::MRD),.req_addr,.req_cookie,.req_len,
        .req_first_be(4'hc),.req_last_be(4'h3),.req_data(2048'b0),.req_target(16'd0),
        .rsp_valid,.rsp_ready,.rsp_cookie,.rsp_len,.rsp_byte_count,.rsp_lower,.rsp_status,.rsp_last,
        .rsp_data,.rsp_poisoned,.transactions_pending,.errors,.irq_valid(1'b0),.turn_off(1'b0),
        .mem_rsp_valid(1'b0),.correctable(2'd0),.rejected_poison(2'd0),.fatal_error(2'd0));

    logic [63:0] request[4];
    always @(posedge clk) if (rst_n) begin
        if (errors!==0 || req_error || (rx_tlp_valid & rx_ready)!==rx_tlp_valid)
            $fatal(1,"TL error or blocked packet");
        if (req_valid) begin
            if ({req_ready,tx_valid[1]}!=={grant,grant}) $fatal(1,"admission %h",req_cookie);
            if (grant) begin
                if (tx_dwords[21:11]!==3 || tx_tlp[T+:8]!==0 || address_of(tx_tlp[T+:128])!==req_addr ||
                    length_dw(tx_tlp[T+:32])!==req_len || tx_tlp[T+56+:8]!==8'h3c ||
                    tx_tlp[T+32+:16]!==swap16(EP) || tx_tlp[T+48+:8]!==8'(req_cookie[1:0]!=0))
                    $fatal(1,"MRd header or reused Tag %h",req_cookie);
                request[req_cookie[1:0]]=tx_tlp[T+:64];
            end
        end
    end

    task automatic offer(input int id, words, input bit ready_now);
        req_valid=1; req_len=words; req_cookie='hc000+id; grant=ready_now;
    endtask
    task automatic cfg(input int off, value, input bit readback=0, input logic [3:0] be=1);
        logic [127:0] h;
        h=request_header(readback ? CFG_RD : CFG_WR,off,EP,0,0,3,1,off=='h070 ? be : 3,0);
        rx_tlp[T+:128]={readback ? 32'b0 : value,h[95:0]};
        rx_dwords[21:11]=readback ? 3 : 4; rx_tlp_valid=2;
        @(negedge clk); rx_tlp_valid=0; req_valid=0;
        if (tx_valid[2]!==1'b1 || tx_dwords[32:22]!==(readback ? 4 : 3) ||
            tx_tlp[2*T+:96]!==completion_header(h[63:0],EP,SC,readback,4,0) ||
            (readback && tx_tlp[2*T+99]!==value[3])) $fatal(1,"configuration %h",off);
        @(negedge clk);
    endtask

    // The first and last DW each have two inactive bytes. Preserve DW
    // placement and compare every enabled byte after the application resumes.
    task automatic fragment(input int id, part);
        int span, parts, bytes, lower, remaining;
        logic [W-1:0] payload, mask;
        span=id==1 ? 256 : 128;
        parts=id<2 ? 16 : id==2 ? 8 : 4;
        bytes=span-(part==0 ? 60 : 0);
        lower=part==0 ? 62 : 0;
        remaining=(parts-part)*span-lower-2;
        payload=0; mask=0;
        for (int i=0;i<bytes;i++) begin
            payload[8*i+:8]=8'(93*id+19*part+37*i+7);
            mask[8*i+:8]=8'hff;
        end
        if (part==0) mask[15:0]=0;
        if (part==parts-1) mask[8*bytes-16+:16]=0;
        if (!rsp_ready) begin
            rx_tlp[2*T+:T]={64'd0,payload,completion_header(request[id],0,SC,bytes/4,remaining,lower)};
            rx_dwords[32:22]=3+bytes/4; rx_tlp_valid=4;
            @(negedge clk); rx_tlp_valid=0;
        end else begin
            @(posedge clk);
            if (rsp_valid!==1'b1 || rsp_cookie!=='hc000+id || rsp_status!==SC || rsp_poisoned!==0 ||
                rsp_len!==bytes/4 || rsp_lower!==lower || rsp_byte_count!==remaining ||
                rsp_last!==(part==parts-1) || (rsp_data & mask)!==(payload & mask))
                $fatal(1,"response %0d/%0d",id,part);
            @(negedge clk);
        end
    endtask

    task automatic interleave;
        // B retires before A. Its 16 queued packets free 16 of 32 slots for C.
        for (int i=0;i<16;i++) begin
            if (!(i%2)) fragment(0,i/2);
            fragment(1,i);
        end
        if (!rsp_ready) begin
            grant=1; @(negedge clk);
            offer(3,113,0);
        end
        // C reuses B's Tag with the 64 B setting. D waits for C to free eight slots.
        for (int i=0;i<8;i++) begin
            if (i<7) fragment(0,8+i);
            fragment(2,i);
        end
        if (!rsp_ready) begin
            grant=1; @(negedge clk); req_valid=0;
        end
        for (int i=0;i<4;i++) fragment(3,i);
        fragment(0,15);
    endtask

    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        cfg(4,4); cfg('h068,'h5020); // BME, MPS 256 B, MRRS 4096 B
        cfg('h070,0,1);
        // Each DMA read handshakes on the edge accepting the configuration write.
        offer(0,497,1);  cfg('h070,8); cfg('h070,8,1);
        // A write to the next byte must preserve RCB for the second request.
        cfg('h070,0,0,2); cfg('h070,8,1);
        offer(1,1009,1); cfg('h070,0); cfg('h070,0,1);
        // A and B reserve 32 slots each. Two Tags are still free.
        offer(2,241,0); interleave();
        if (transactions_pending!==1'b0) $fatal(1,"Tag still live");
        rsp_ready=1; interleave();
        if (rsp_valid!==1'b0) $fatal(1,"extra response");
        $display("PASS EP Link Control byte writes 64/128/128/64, same-edge MRd, 2 Tag reuses and 44 ordered partial-BE responses");
        $finish;
    end
endmodule
