// Exercise asynchronous loss of the data link as seen by the two TL roles.
module loss_scenario #(parameter bit ROOT=0) (input logic clk, output logic done);
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit rst_n, up, write, req_valid, rsp_ready, turn_off;
    bit [11:0] addr;
    bit [31:0] wdata;
    bit [15:0] cookie;
    bit [2:0] op;
    bit [3:0] mask=4'hf;
    wire [12:0] rsp_byte_count;
    wire [6:0] rsp_lower;
    bit [2:0] rx_valid;
    bit [T*3-1:0] rx;
    wire [2:0] tx_valid, rx_ready, rsp_status, target_speed;
    wire [T*3-1:0] tx;
    wire [31:0] rdata;
    wire [15:0] bdf, rsp_cookie;
    wire [63:0] bar0;
    wire ready, rejected, rsp_valid, rsp_last, irq, ack, busy;
    wire [pcie_tlp_pkg::POST_CFG_W-1:0] posted_cfg;
    pcie_tl #(.ROOT_PORT(ROOT),.LANES(1)) dut(
        .posted_cfg,.io_cfg(),.rx_posted_cfg(posted_cfg),
        .rx_np_upstream(1'b0),.old_post(1'b0),.rx_cpl_prior('0),.rx_cpl_level(7'd0),
        .clk,.rst_n,.aspm_reject(1'b0),.tick_us(1'b1),.cpl_tick_us(1'b1),.link_up(up),.dl_up(up),.dl_active(up),.outstanding(1'b0),
        .state(up ? pcie_pkg::L0 : pcie_pkg::DET_QUIET),.gen(3'd1),.link_width(5'd1),.tx_precode(1'b0),
        .feature_valid(1'b0),.eq_status(12'd0),.retimers(2'd0),.remote_features(23'd0),
        .eq_event(3'd0),.enhanced_rx(2'd0),.bw_event(2'd0),.gen2_deemphasis(1'b0),
        .lane_error(1'b0),.parity_error(1'b0),.first_parity_error(1'b0),.second_parity_error(1'b0),
        .trained_presets(15'h0444),.margin_status(16'h0),
        .correctable(2'b0),.rejected_poison(2'b0),.fatal_error(2'b0),.target_speed,.tx_valid,.tx_ready({3{up}}),.tx_tlp(tx),
        .rx_tlp_valid(rx_valid),.rx_ready,.rx_tlp(rx),.rx_dwords({11'd0,11'd4,11'd0}),
        .csr_write(write),.csr_addr(addr),.csr_be(4'hf),.csr_wdata(wdata),.csr_rdata(rdata),
        .req_valid,.req_op(op),.req_addr(64'h81000004),.req_target(16'h100),
        .req_cookie(cookie),.req_len(11'd1),.req_first_be(mask),.req_last_be(4'd0),
        .req_data(1024'd0),.req_ready(ready),.req_error(rejected),.transactions_pending(busy),
        .rsp_valid,.rsp_ready,.rsp_cookie,.rsp_status,.rsp_last,.rsp_byte_count,.rsp_lower,
        .mem_p_ready(1'b1),.mem_np_ready(1'b1),
        .mem_rsp_valid(1'b0),.mem_abort(1'b0),.mem_rdata(1024'd0),.irq_valid(1'b0),
        .root_irq(irq),.turn_off,.turn_off_ack(ack),.bar0,.bdf);
    // EP issues only reads here. Monitor every Posted handshake,
    // including pulses while the application is waiting for its result.
    bit reported;
    always @(posedge clk) if (!ROOT && up && tx_valid[0]) begin
        if (dut.d3hot || reported || tx[127:0]!==message_header(16'h200,0,8'h31))
            $fatal(1,"early, duplicate or incorrect timeout Message");
        reported<=1;
    end
    task automatic program_dw(input logic [11:0] off, input logic [31:0] val);
        logic [127:0] hdr;
        if (ROOT) begin
            addr=off; wdata=val; write=1;
            @(negedge clk); write=0;
        end else begin
            hdr=request_header(CFG_WR,off,16'h0200,0,0,7,1,15,0);
            rx[T+:128]={val,hdr[95:0]}; rx_valid=2;
            @(negedge clk); rx_valid=0;
            if (!tx_valid[2] || tx[2*T+53+:3]!=SC) $fatal(1,"config write");
            @(negedge clk);
        end
    endtask
    task automatic issue(input int index, input bit posted);
        req_valid=1; cookie=index; op=posted ? MWR : MRD; #1;
        if (!ready || rejected!==(!up && posted) || (!up && |tx_valid)) $fatal(1,"request %0d",index);
        @(negedge clk); req_valid=0;
    endtask
    task automatic check_ur(input int index, input logic [12:0] bytes, input logic [6:0] lower);
        if ({rsp_valid,rsp_cookie,rsp_status,rsp_last,rsp_byte_count,rsp_lower} !==
            {1'b1,16'(index),UR,1'b1,bytes,lower}) $fatal(1,"UR response %0d",index);
    endtask
    task automatic drain(input int first, count);
        rsp_ready=1;
        for (int i=first;i<first+count;i++) begin
            check_ur(i,4,4);
            @(negedge clk);
        end
        rsp_ready=0;
    endtask
    initial begin
        done=0;
        repeat(3) @(negedge clk); rst_n=1; up=1;
        repeat(3) @(negedge clk);
        program_dw(4,6);
        if (ROOT) begin
            program_dw(12'h020,32'h81008100);
            program_dw(12'h078,32'h01001000);
            #1;
            if (rdata!=32'h00401000 || irq) $fatal(1,"fixed attachment");
            for (int i=0;i<8;i++) issue(i,0);
            if (!busy) $fatal(1,"missing reservations");
            up=0; @(negedge clk);
            if (!irq || rdata!=32'h01401000) $fatal(1,"link change notification");
            program_dw(12'h078,32'h01001000);
            up=1; repeat(9) @(negedge clk);
            if (!irq) $fatal(1,"missing reconnect");
            drain(0,8);
            if (busy || rsp_valid) $fatal(1,"leaked completion");
            addr=12'h020; #1;
            if (rdata!=32'h81008100) $fatal(1,"RP lost configuration");
            issue(0,0); turn_off=1; @(negedge clk); turn_off=0;
            up=0; repeat(3) @(negedge clk);
            if (!ack) $fatal(1,"pending TurnOff lost");
            // One aborted request and 63 local URs fill the FIFO. A
            // masked read can enter on the same edge its first entry leaves.
            for (int i=1;i<64;i++) issue(i,0);
            issue(65,1);
            req_valid=1; cookie=64; op=MRD; mask=4'b0110;
            repeat(3) begin
                #1; check_ur(0,4,4);
                if ({ready,rejected,tx_valid}!==0) $fatal(1,"local UR full");
                @(negedge clk);
            end
            rsp_ready=1; #1;
            if ({ready,rejected,tx_valid}!==5'b10000) $fatal(1,"local UR reuse");
            check_ur(0,4,4);
            @(negedge clk); req_valid=0;
            drain(1,63);
            check_ur(64,2,5);
            rsp_ready=1;
            @(negedge clk);
            if (busy || rsp_valid) $fatal(1,"local UR drain");
        end else begin
            program_dw(12'h010,32'h91234000);
            program_dw(12'h090,2);
            if (bdf!=16'h200 || bar0!=64'h91234000) $fatal(1,"EP programming");
            program_dw(12'h068,2);
            program_dw(12'h088,16);
            issue(7,0);
            // Deliberately leave a read unanswered when entering D3hot.
            program_dw(12'h044,3);
            repeat(21000) @(negedge clk);
            if (!busy || rsp_valid) $fatal(1,"disabled timer expired");
            program_dw(12'h088,0);
            repeat(19995) @(negedge clk);
            if (rsp_valid) $fatal(1,"deadline counted disabled clocks");
            wait(rsp_valid); @(negedge clk);
            if (rsp_status!=TIMEOUT || rsp_cookie!=7) $fatal(1,"restart timer");
            rsp_ready=1; @(negedge clk); rsp_ready=0;
            if (reported) $fatal(1,"timeout Message in D3hot");
            program_dw(12'h044,0); @(negedge clk);
            if (!reported) $fatal(1,"lost timeout notification on D0");
            $display("PASS timeout response in D3hot, one ERR_NONFATAL on return to D0");
            issue(0,0);
            up=0; repeat(2) @(negedge clk);
            if (busy || bar0 || bdf || rsp_valid || target_speed!=2) $fatal(1,"EP DL_Down reset");
            up=1; req_valid=1; #1;
            if (!ready || !rejected) $fatal(1,"BME retained");
        end
        done=1;
    end
endmodule
module tb_disconnect;
    bit clk;
    wire [1:0] done;
    always #5 clk=!clk;
    loss_scenario #(0) ep(clk,done[0]);
    loss_scenario #(1) rp(clk,done[1]);
    initial begin
        wait(&done);
        $display("PASS DL_Down: 8 tags, 64 local response slots, UR, root status, TurnOff, timeout enable and EP reset");
        $finish;
    end
    initial #500000 $fatal(1,"disconnect timeout");
endmodule
