// A host read accepted before DL_Down can finish after the new link comes up.
// Exercise only the public transaction-layer ports (Base 5.0 2.9.1, 2.3.1.1).
module tb_rsp_disconnect;
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    localparam logic [31:0] OLD=32'haaaa0011, NEW_DATA=32'hbbbb0022;
    bit clk;
    always #5 clk=!clk;
    wire [1:0] done;
    for (genvar p=0;p<2;p++) begin : port
        localparam bit RP=p==1;
        localparam logic [15:0] SRC=RP ? 16'h0100 : 16'h0008;
        bit rst_n, up, finished, turn_off, csr_write, np_valid, post, hold_post, mem_rsp_valid, mem_abort;
        bit [127:0] np;
        bit [31:0] data;
        wire [31:0] csr_rdata;
        wire [POST_CFG_W-1:0] posted_cfg;
        wire [41:0] io_cfg;
        wire [2:0] tx_valid, rx_ready;
        wire [3*T-1:0] tx_tlp;
        wire [32:0] tx_dwords;
        wire [3:0] errors;
        wire mem_np_valid, mem_np_write, mem_np_io, mem_p_valid, mem_rsp_ready;
        wire [63:0] mem_np_addr, mem_p_addr;
        wire [1023:0] mem_p_data;
        wire [127:0] wr=request_header(MWR,'h200,0,SRC,0,0,1,15,0);
        wire [127:0] cpl=tx_tlp[2*T+:128];
        assign done[p]=finished;
        pcie_tl #(.ROOT_PORT(RP),.ROOT_ID(16'h0008),.LANES(1)) dut(
            .clk,.rst_n,.tick_us(1'b0),.cpl_tick_us(1'b0),.link_up(up),.dl_up(up),.dl_active(up),
            .state(up ? pcie_pkg::L0 : pcie_pkg::HOT_RESET),.gen(3'd5),.link_width(5'd1),
            .outstanding(1'b0),.aspm_reject(1'b0),.tx_precode(1'b0),.feature_valid(1'b0),
            .remote_features(23'd0),.eq_status(12'd0),.eq_event(3'd0),.enhanced_rx(2'd0),
            .bw_event(2'd0),.gen2_deemphasis(1'b0),.retimers(2'd0),.lane_error(1'b0),
            .parity_error(1'b0),.first_parity_error(1'b0),.second_parity_error(1'b0),
            .trained_presets(15'd0),.margin_status(16'd0),.correctable(2'd0),.fatal_error(2'd0),
            .posted_cfg,.io_cfg,.rx_posted_cfg(posted_cfg),.rx_np_upstream(upstream_np(np,posted_cfg,io_cfg)),
            .rx_oversize(2'd0),.rejected_poison(2'd0),.old_post(!up),.rx_cpl_level(7'd0),.rx_cpl_prior(4'd0),
            .rx_tlp_valid({1'b0,np_valid,post}),.rx_ready,
            .rx_tlp({T'(0),T'(np),T'({32'hfeed1234,wr[95:0]})}),
            .rx_dwords({11'd0,np[6] ? 11'd4 : 11'd3,11'd4}),
            .tx_valid,.tx_ready(3'b111),.tx_tlp,.tx_dwords,
            .csr_write,.csr_addr(csr_write ? 12'h004 : 12'h01c),.csr_be(4'h1),.csr_wdata(32'd4),.csr_rdata,
            .req_valid(1'b0),.req_op(3'd0),.req_addr(64'd0),.req_target(16'd0),.req_cookie(16'd0),
            .req_len(11'd1),.req_first_be(4'hf),.req_last_be(4'h0),.req_data(1024'd0),.rsp_ready(1'b1),
            .mem_p_valid,.mem_p_ready(!hold_post),.mem_p_addr,.mem_p_data,
            .mem_np_valid,.mem_np_ready(1'b1),.mem_np_addr,.mem_np_write,.mem_np_io,
            .mem_rsp_valid,.mem_rsp_ready,.mem_abort,.mem_rdata({992'd0,data}),
            .irq_valid(1'b0),.turn_off,.errors);

        bit expect_cpl, expect_off, waiting, signaled_ca;
        always @(posedge clk) if (rst_n) begin
            if (errors!==0 || (RP && !csr_write && csr_rdata[31:16]!==(signaled_ca ? 16'h0800 : 0)))
                $fatal(1,"RP=%b errors=%h secondary=%h",RP,errors,csr_rdata[31:16]);
            if (tx_valid!=={expect_cpl,1'b0,expect_off})
                $fatal(1,"RP=%b unexpected TX %b %h",RP,tx_valid,cpl);
            if (mem_p_valid!==post || (post && (rx_ready[0]!== !hold_post || mem_p_addr!=='h200 ||
                                               mem_p_data[31:0]!==32'hfeed1234)))
                $fatal(1,"RP=%b Posted bypass up=%b",RP,up);
            if (!up && mem_rsp_ready!==(RP && waiting)) $fatal(1,"RP=%b response on down",RP);
            if (mem_np_valid && waiting && !(mem_rsp_valid && mem_rsp_ready))
                $fatal(1,"new application read before stale reply drained");
        end
        task automatic send_np;
            np_valid=1;
            do @(posedge clk); while (!rx_ready[1]);
            @(negedge clk); np_valid=0;
        endtask
        task automatic enable_port;
            if (RP) begin
                csr_write=1;
                @(negedge clk); csr_write=0;
            end else begin
                np=request_header(CFG_WR,4,16'h0100,SRC,0,8'h10,1,15,0);
                np[127:96]=2;
                send_np();
                expect_cpl=1;
                if (cpl[7:0]!==CPL || cpl[55:53]!==SC) $fatal(1,"EP Command write");
                @(negedge clk); expect_cpl=0;
            end
        endtask
        task automatic read_mem(input logic [63:0] a, input logic [7:0] tag, input bit queued=0);
            np=request_header(MRD,a,0,SRC,0,tag,1,15,0);
            send_np();
            post=queued; hold_post=queued;
            do @(posedge clk); while (!mem_np_valid);
            if (mem_np_addr!==a || mem_np_write || mem_np_io) $fatal(1,"read %h",a);
            @(negedge clk);
        endtask
        task automatic answer(input logic [31:0] value, input bit abort_read);
            data=value; mem_abort=abort_read; mem_rsp_valid=1;
            do @(posedge clk); while (!mem_rsp_ready);
            @(negedge clk); mem_rsp_valid=0; mem_abort=0;
        endtask
        task automatic reconnect(input int delay_cycles, input bit old_abort);
            read_mem('h080,8'h11,RP);
            up=0;
            if (RP) begin
                waiting=1;
                fork
                    begin
                        repeat(delay_cycles) @(negedge clk);
                        answer(OLD,old_abort);
                        waiting=0;
                    end
                    begin
                        // One queued write during DL_Down, another on the new link.
                        @(negedge clk); hold_post=0;
                        @(negedge clk); post=0; up=1;
                        @(negedge clk); post=1;
                        @(negedge clk); post=0;
                        read_mem('h144,8'h22);
                    end
                join
            end else begin
                // The EP application cancels its old operation on DL_Down.
                repeat(2) @(negedge clk); up=1;
                enable_port();
                read_mem('h144,8'h22);
            end
            answer(NEW_DATA,0);
            expect_cpl=1;
            if (tx_dwords[32:22]!==4 || cpl[7:0]!==CPLD || cpl[55:53]!==SC ||
                cpl[95:64]!=={8'h44,8'h22,swap16(SRC)} || cpl[127:96]!==NEW_DATA)
                $fatal(1,"RP=%b delay=%0d abort=%b CplD=%h",RP,delay_cycles,old_abort,cpl);
            @(negedge clk); expect_cpl=0;
            repeat(2) @(negedge clk);
        endtask
        initial begin
            repeat(2) @(negedge clk); rst_n=1; up=1;
            enable_port();
            if (RP) for (int i=0;i<2;i++) begin
                reconnect(0,i[0]);
                reconnect(1,i[0]);
                reconnect(2,i[0]);
                reconnect(7,i[0]);
            end else reconnect(0,0);
            if (RP) begin
                // A response from a lost link must not delay power messages
                // on the next one. Drop that link once more before draining.
                read_mem('h084,8'h12);
                waiting=1; up=0;
                @(negedge clk); up=1; turn_off=1;
                @(negedge clk); turn_off=0; expect_off=1;
                if (tx_tlp[127:0]!==message_header(16'h0008,3,8'h19) || tx_dwords[10:0]!==4)
                    $fatal(1,"missing PME_Turn_Off");
                @(negedge clk); expect_off=0; up=0;
                repeat(2) @(negedge clk); up=1;
                answer(OLD,1);
                waiting=0;
                read_mem('h100,8'h33);
                answer(0,1);
                expect_cpl=1; signaled_ca=1;
                if (tx_dwords[32:22]!==3 || cpl[7:0]!==CPL || cpl[55:53]!==CA ||
                    cpl[87:64]!=={8'h33,swap16(SRC)}) $fatal(1,"missing live CA");
                @(negedge clk); expect_cpl=0;
            end
            finished=1;
        end
    end
    initial begin
        wait (&done);
        $display("PASS TL: RP disconnect, Posted bypass, repeated disconnect, power message, live CA and EP cancellation");
        $finish;
    end
    initial #5000 $fatal(1,"response handshake timeout, done=%b",done);
endmodule
