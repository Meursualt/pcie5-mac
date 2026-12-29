// Base 5.0 3.6.2.1. A full retry buffer fits inside the timer at x2.
// After Recovery at x1 the first replay takes longer than the limit.
// MODE 0 retires all, 1 ACKs a prefix after the restart, 2 waits for
// rollover, 3 advances the head while the expiring pass is still on wire.
// MODE 4/5 place a duplicate Nak inside the last frame before/at expiry.
module tb_replay_downshift #(parameter int MODE=0);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    localparam int PACKETS=MODE>=4 ? 184 : 256;
    bit clk, rst_n, l0, narrow, send, pause_req;
    bit [1183:0] cpl;
    bit [31:0] response;
    bit [3:0] keys;
    wire [63:0] data;
    wire [7:0] k;
    wire [2:0] ready;
    wire active, paused, timeout, outstanding, recovery, rollover, protocol_error, bad_dllp, fc_error;
    always #(narrow ? 4 : 8) clk=!clk;
    pcie_dl #(.LANES(2),.RETRY_DEPTH(256)) dut(
        .clk,.rst_n,.link_up(rst_n),.in_l0(l0),.tx_hold(1'b0),.capture_data(l0),
        .gen(narrow ? 3'd2 : 3'd1),.link_width(narrow ? 5'd1 : 5'd2),
        .pclk_rate(5'(narrow)),.symbol_step(l0),.tx_take(l0),.pause_req,
        .block_offset(4'd0),.stream_paused(paused),.tx_data(data),.tx_k(k),
        .rx_valid(l0),.block_start(1'b0),.os_boundary(1'b0),.rx_error(1'b0),
        .rx_data(active ? {32'b0,response} : data),.rx_k(active ? {4'b0,keys} : k),
        .link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),.mps(3'd0),
        .dl_active(active),.tx_valid({send,2'b0}),.tx_tlp({cpl,2368'b0}),
        .tx_dwords({11'd35,22'b0}),.tx_ready(ready),.rx_ready(3'd7),.posted_cfg(1'b0),
        .aspm_reject(1'b0),.pm_valid(1'b0),.block_tlp(1'b0),.ack_only(1'b0),.pm_type(8'b0),
        .recovery_req(recovery),.replay_rollover(rollover),.outstanding,.bad_dllp,.replay_timeout(timeout),
        .protocol_error,.fc_error);

    int symbols, origin, passes, count, timeouts, tail, delay;
    wire [11:0] seq={data[11:8],data[23:16]};
    always @(posedge clk) if (rst_n) begin
        if (timeout) timeouts++;
        if (protocol_error || bad_dllp || fc_error ||
            (recovery && !(MODE==2 && timeouts==4 && rollover))) $fatal(1,"DL error");
        if (narrow && l0) begin
            if (k[0] && data[7:0]==STP) begin
                if (rollover) $fatal(1,"replay before retraining");
                if (seq==0 || (MODE==3 && passes==1 && timeouts==2)) begin
                    if (passes && count<128) $fatal(1,"short replay prefix");
                    passes++;
                    if (passes!=timeouts) $fatal(1,"pass %0d after %0d timeouts, interval %0d symbols",passes,timeouts,symbols-origin);
                    count=MODE==3 && passes==2 ? 192 : 0;
                    if (passes==2) begin
                        delay=symbols-origin;
                        if (delay<24000 || delay>31000+148)
                            $fatal(1,"second replay after %0d symbols",delay);
                    end
                end
                if (seq!==count || tail!=0) $fatal(1,"replay sequence %h",seq);
                count++;
                tail=symbols+144;
            end
            if (tail!=0 && symbols==tail) begin
                if (!k[3] || data[31:24]!==END_K) $fatal(1,"truncated replay");
                if (passes==1 && count==1) origin=symbols+3;
                tail=0;
            end
            symbols+=4;
        end
    end

    task automatic ack(input logic [11:0] n, input bit nak=0);
        logic [31:0] p;
        p=ack_packet(nak,n);
        @(negedge clk); keys=1; response={p[23:0],SDP};
        @(negedge clk); keys=8; response={END_K,dllp_crc(p),p[31:24]};
        @(negedge clk); keys=0; response=0;
    endtask
    initial begin
        repeat(3) @(negedge clk);
        rst_n=1; l0=1;
        wait(active);
        @(negedge clk);
        send=1;
        for (int n=0;n<PACKETS;n++) begin
            cpl[95:0]=pcie_tlp_pkg::completion_header({8'hff,8'(n),16'h1234,32'h20000000},
                                                      16'h100,3'd0,11'd32,13'd128,7'd0);
            do @(posedge clk); while (!ready[2]);
            @(negedge clk);
        end
        send=0; pause_req=1;
        do @(posedge clk); while (!paused);
        @(negedge clk); l0=0;
        repeat(7000) @(negedge clk);
        if (!active || !outstanding || timeouts) $fatal(1,"retrain lost retry state");
        narrow=1; l0=1; pause_req=0;
        if (MODE>=4) begin
            wait(count==PACKETS);
            // Two beats for SDP through END, one for the decoded Nak.
            if (MODE==5) wait(symbols-origin>=26989);
            ack(12'hfff,1);
            if (tail==0 || timeouts!=1 || !dut.retry.nak || dut.retry.progress ||
                dut.retry.expired!==(MODE==5))
                $fatal(1,"Nak missed last replay frame");
        end
        if (MODE==3) begin
            wait(timeouts==2);
            if (tail==0 || count>=192) $fatal(1,"expiry missed active frame");
            // This ACK covers the interrupted frame and part of the unsent suffix.
            ack(191);
            if (passes!=1 || tail==0 || dut.retry.progress!==1'b1 || dut.retry.ack_d!==12'd191)
                $fatal(1,"ACK missed active frame");
        end
        wait(passes==2);
        if (MODE==2) begin
            wait(rollover);
            @(negedge clk); pause_req=1;
            do @(posedge clk); while (!paused);
            @(negedge clk);
            if (passes!=3 || !rollover || tail!=0) $fatal(1,"rollover missed frame boundary");
            l0=0;
            repeat(64) @(negedge clk);
            if (!active || !outstanding || rollover) $fatal(1,"rollover recovery");
            l0=1; pause_req=0;
            wait(passes==4);
        end
        if (MODE==1 || MODE==2 || MODE>=4) begin
            // The current sequence 0 must finish before skipping to 128.
            ack(127);
            count=128;
        end
        if (MODE!=0) begin
            do @(negedge clk); while (count!=PACKETS || tail!=0);
            if (!outstanding) $fatal(1,"unacknowledged suffix lost");
        end
        ack(PACKETS-1);
        wait(tail==0);
        repeat(3) @(negedge clk);
        if (outstanding || timeouts!=(MODE==2 ? 4 : 2)) $fatal(1,"retry retirement");
        $display("PASS Gen1 x2 to Gen2 x1, mode %0d, %0d timeouts, second replay after %0d symbols",MODE,timeouts,delay);
        $finish;
    end
    initial begin
        repeat(45000) @(posedge clk);
        $fatal(1,"stalled replay at pass %0d seq %0d",passes,count);
    end
endmodule
