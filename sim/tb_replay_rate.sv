// Base 5.0 2.6.1 and 3.6.2.1. One 128 B write exhausts both Posted
// limits. Lose it before delivery, keep LinkUp through retraining and
// require the same packet to cross the other encoding on timeout.
`timescale 1ns/1ps
module tb_replay_rate #(parameter bit DATA_FIRST=0);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    bit clk, rst_n, l0, legacy, stop_stream, send, second, returned;
    bit [63:0] peer;
    bit [7:0] keys;
    wire [63:0] data;
    wire [7:0] k;
    wire [2:0] ready;
    wire active, paused, received, outstanding, timeout, recovery;
    wire bad_dllp, protocol_error, fc_error, framing_error;

    // Model only the PHY service at the DL boundary. W32 Gen3 x2 at
    // 500 MHz has one header slot per 64 beats. Gen1 x1 at 250 MHz
    // takes every fourth clock. SKP slots count time but carry no DL data.
    always #(legacy ? 2 : 1) clk=!clk;
    int clocks, beats;
    wire step=l0 && (legacy ? clocks%4==0 : clocks%2==0 && clocks%130!=128);
    wire skip=beats!=0 && (legacy ? beats%320==0 : beats>=1488 && beats%1488<4);
    wire take=step && !skip;
    wire [3:0] offset={beats[1:0],2'b0};
    wire pause_req=stop_stream || (legacy ? beats%320==319 : beats%1488>=1484);
    wire eds=!legacy && pause_req && offset==12;
    always @(posedge clk) begin
        clocks<=l0 ? clocks+1 : 0;
        beats<=l0 ? beats+int'(step) : 0;
    end

    function automatic logic [1151:0] write_packet(input bit id);
        write_packet[127:0]=pcie_tlp_pkg::request_header(pcie_tlp_pkg::MWR,
            64'h1_00001000+128*id,0,16'h100,0,0,32,15,15);
        for (int i=0;i<32;i++) write_packet[128+32*i+:32]=32'hfeed0000+32*id+i;
    endfunction
    pcie_dl #(.LANES(2),.PIPE_WIDTH(32)) dut(
        .clk,.rst_n,.link_up(rst_n),.in_l0(l0),.tx_hold(1'b0),.capture_data(l0),
        .gen(legacy ? 3'd1 : 3'd3),.mps(3'd0),.link_width(legacy ? 5'd1 : 5'd2),
        .pclk_rate(legacy ? 5'd2 : 5'd3),.symbol_step(step),.tx_take(take),
        .pause_req,.block_offset(offset),.stream_paused(paused),.tx_data(data),.tx_k(k),
        .rx_valid(take),.block_start(!legacy && take && offset==0),
        .os_boundary(!legacy && step && skip && offset==0),.rx_error(1'b0),
        .rx_data(eds ? {EDS_TOKEN,32'b0} : peer),.rx_k(keys),
        .link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),.dl_active(active),
        .tx_valid({2'b0,send}),.tx_tlp({2400'b0,write_packet(second)}),.tx_dwords(33'd36),
        .tx_ready(ready),.rx_ready(3'd7),.posted_cfg(1'b0),.io_cfg(42'd0),
        .aspm_reject(1'b0),.pm_valid(1'b0),.block_tlp(1'b0),.ack_only(1'b0),.pm_type(8'd0),
        .received_dllp(received),.recovery_req(recovery),.outstanding,.replay_timeout(timeout),
        .bad_dllp,.protocol_error,.fc_error,.framing_error);

    task automatic dllp(input logic [31:0] p);
        if (legacy) begin
            peer={32'b0,p[23:0],SDP}; keys=1;
            do @(posedge clk); while (!take);
            @(negedge clk); peer={32'b0,END_K,dllp_crc(p),p[31:24]}; keys=8;
        end else peer={dllp_crc(p),p,SDP_TOKEN};
        do @(posedge clk); while (!take);
        @(negedge clk); peer=0; keys=0;
        if (received!==1'b1) $fatal(1,"peer DLLP %h",p);
    endtask
    task automatic advertise(input logic [1:0] phase);
        dllp(fc_packet(phase,POSTED,1,8,0,0));
        dllp(fc_packet(phase,NONPOSTED,1,1,0,0));
        if (phase!=UPDATE) dllp(fc_packet(phase,COMPLETION,0,0,0,0));
    endtask

    // Compare all 152 wire bytes, including the sequence, payload and
    // serial reference CRC. The initial frame and its retry both use ID 0.
    function automatic logic [1215:0] frame(input bit old_code, id);
        logic [1151:0] body;
        logic [31:0] c;
        body=write_packet(id);
        c=seq_crc(12'(id));
        for (int i=0;i<144;i++) c=crc_byte(c,body[8*i+:8]);
        return old_code ? {END_K,~c,body,8'(id),8'b0,STP} :
                          {~c,body,stp_token(38,12'(id))};
    endfunction
    logic [1215:0] expected;
    logic [31:0] fc;
    int left, packets, accepts, timeouts, origin, prefix, suffix, symbols;
    int updates[0:1], last_fc[0:1];
    bit pending_fc, pool;
    always @(posedge clk) if (rst_n) begin
        if (recovery || bad_dllp || protocol_error || fc_error || framing_error)
            $fatal(1,"DL error at Gen%0d clock %0d",legacy ? 1 : 3,clocks);
        if (packets!=0 && !active) $fatal(1,"DL state lost");
        // Independently count every four-symbol service after the first frame.
        // SKP slots advance this count even though the DL cannot send then.
        if (timeout!==(symbols==27000 && timeouts==0)) $fatal(1,"timeout at %0d symbols",symbols);
        if (timeout) timeouts++;
        if (step && packets==1 && !timeouts) symbols+=4;
        if (ready[0]) begin
            if (!take || accepts>1 || (accepts==1 && !returned)) $fatal(1,"Posted credit");
            accepts++;
        end
        if (take && active) begin
            if (left==0 && !pending_fc && (legacy ? k[0] && data[7:0]==STP : data[3:0]==4'hf)) begin
                if (legacy!=(packets!=0) || packets>2 || (packets==2 && !returned))
                    $fatal(1,"unexpected TLP %0d",packets);
                if (packets==1) begin
                    suffix=clocks;
                    if (timeouts!=1 || prefix+suffix<24000 || prefix+suffix>31000)
                        $fatal(1,"replay interval %0d + %0d",prefix,suffix);
                end
                expected=frame(legacy,packets==2);
                left=legacy ? 38 : 19;
            end
            if (left!=0) begin
                if (legacy ? {k,data}!=={left==38 ? 8'd1 : left==1 ? 8'd8 : 8'd0,32'd0,expected[31:0]} :
                             {k,data}!=={8'd0,expected[63:0]})
                    $fatal(1,"TLP %0d, %0d beats left",packets,left);
                expected=expected>>(legacy ? 32 : 64);
                left--;
                if (left==0) begin
                    if (!legacy) origin=2*clocks+3; // last symbol on both lanes
                    packets++;
                end
            end else if (pending_fc) begin
                if ({k,data}!=={8'd8,32'd0,END_K,dllp_crc(fc),fc[31:24]}) $fatal(1,"UpdateFC tail");
                pending_fc=0;
            end else if (legacy && k[0]) begin
                pool=data[12];
                fc=fc_packet(UPDATE,2'(pool),8,pool ? 8 : 64,0,0);
                if ({k,data}!=={8'd1,32'd0,fc[23:0],SDP}) $fatal(1,"UpdateFC head");
                if (clocks-last_fc[pool]>11250) $fatal(1,"UpdateFC after 45 us");
                last_fc[pool]=clocks;
                updates[pool]++;
                pending_fc=1;
            end else if ({k,data}!=={8'b0,eds ? EDS_TOKEN : 32'b0,32'b0})
                $fatal(1,"unexpected stream data %h",data);
            if (eds && !paused) $fatal(1,"missed EDS");
        end
    end

    initial begin
        repeat(3) @(negedge clk);
        rst_n=1; l0=1;
        repeat(2) @(negedge clk);
        advertise(FC1); advertise(FC2);
        while (!active) @(negedge clk);
        send=1;
        while (accepts==0) @(negedge clk);
        second=1;
        while (packets==0 || 2*clocks-origin<12600) @(negedge clk);
        stop_stream=1;
        do @(posedge clk); while (!paused);
        repeat(2) @(negedge clk);
        prefix=2*clocks-origin; // 2 symbols per Gen3 PCLK, 1 per Gen1 PCLK
        l0=0; stop_stream=0;
        repeat(8) @(negedge clk);
        legacy=1;
        repeat(62500) @(negedge clk); // 250 us, both timers inactive
        if (!outstanding || timeouts) $fatal(1,"retry state during Recovery");
        l0=1;
        // Keep the partner's cumulative limits unchanged every 24 us.
        for (int i=0;i<3;i++) begin
            while (clocks<6000*i) @(negedge clk);
            advertise(UPDATE);
            if (updates[0]==0 || updates[1]==0) $fatal(1,"missing resume updates");
        end
        while (packets<2) @(negedge clk);
        dllp(ack_packet(0,0));
        repeat(12) @(negedge clk);
        if (outstanding || accepts!=1) $fatal(1,"ACK changed credits");
        dllp(fc_packet(UPDATE,POSTED,DATA_FIRST ? 1 : 2,DATA_FIRST ? 16 : 8,0,0));
        repeat(12) @(negedge clk);
        if (accepts!=1) $fatal(1,"one credit pool alone released the write");
        dllp(fc_packet(UPDATE,POSTED,2,16,0,0));
        returned=1;
        while (accepts!=2) @(negedge clk);
        send=0;
        while (packets<3) @(negedge clk);
        dllp(ack_packet(0,1));
        repeat(8) @(negedge clk);
        if (outstanding || timeouts!=1 || updates[0]<2 || updates[1]<2 ||
            clocks-last_fc[0]>11250 || clocks-last_fc[1]>11250) $fatal(1,"retirement or refresh");
        $display("PASS Gen3 x2 to Gen1 x1, replay %0d + %0d symbols, P/NP updates %0d/%0d, data first %b",
                 prefix,suffix,updates[0],updates[1],DATA_FIRST);
        $finish;
    end
    initial begin
        repeat(100000) @(posedge clk);
        $fatal(1,"stalled after %0d TLPs and %0d accepts",packets,accepts);
    end
endmodule
