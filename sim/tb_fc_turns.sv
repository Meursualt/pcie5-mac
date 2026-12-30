// Base 5.0 2.6.1 and 3.4.2. Keep three returned PH credits below
// a scale-4 quantum, then complete the quantum during Recovery.
`timescale 1ns/1ps
module tb_fc_turns;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    bit clk, rst_n, l0, legacy, stop_stream, run, release_one, drain;
    int clocks, beats, accepted, delivered, acked, h_limit, d_limit;
    wire [1:0] active, scaled, paused, outstanding;
    wire [1:0] bad_tlp, bad_dllp, timeout, proto, fc_err, overflow, frame_err, recover, malformed;
    wire [2:0] ready[2], valid[2];
    wire [3551:0] packets[2];
    wire [32:0] sizes[2];
    wire [255:0] line[2];
    wire [31:0] keys[2];
    logic [255:0] data[2];
    logic [31:0] k[2];
    bit rx_step, head, boundary, wrapped;

    // PHY service only. Both x8 W32 ports share a 250 MHz PCLK and
    // a registered channel. The last Gen3 data block ends with EDS.
    always #2 clk=!clk;
    wire step=l0 && (legacy ? !clocks[0] : clocks%65!=64);
    wire [3:0] offset={beats[1:0],2'b0};
    always @(posedge clk) begin
        clocks<=l0 ? clocks+1 : 0;
        beats<=l0 ? beats+int'(step) : 0;
        rx_step<=step;
        head<=step && !legacy && offset==0;
        boundary<=rx_step && !l0;
        for (int i=0;i<2;i++) begin
            data[i]<=line[i];
            k[i]<=keys[i];
        end
    end
    function automatic logic [127:0] write_packet(input int id);
        return {32'hfeed0000+id,96'h00100000_0f000000_01000040};
    endfunction
    wire pop=delivered<895 || release_one || drain;
    for (genvar p=0;p<2;p++) begin : partner
        pcie_dl #(.ROOT_PORT(p==0),.LANES(8),.PIPE_WIDTH(32),.RX_DEPTH(p==1 ? 128 : 8)) dut(
            .clk,.rst_n,.link_up(rst_n),.in_l0(l0),.tx_hold(1'b0),.capture_data(l0 || rx_step || boundary),
            .gen(legacy ? 3'd2 : 3'd3),.mps(3'd0),.link_width(5'd8),.pclk_rate(5'd2),
            .symbol_step(step),.tx_take(step),.pause_req(stop_stream),.block_offset(offset),
            .stream_paused(paused[p]),.tx_data(line[p]),.tx_k(keys[p]),
            .rx_valid(rx_step),.block_start(head),.os_boundary(boundary),.rx_error(1'b0),
            .rx_data(data[1-p]),.rx_k(k[1-p]),.link_disable(1'b0),.feature_enable(1'b1),
            .extended_sync(1'b0),.dl_active(active[p]),.scaled(scaled[p]),
            .tx_valid({2'b0,p==0 && run && accepted<1025}),.tx_tlp(3552'(write_packet(accepted))),
            .tx_dwords(33'd4),.tx_ready(ready[p]),.posted_cfg(1'b0),.io_cfg(42'd0),
            .rx_tlp_valid(valid[p]),.rx_tlp(packets[p]),.rx_dwords(sizes[p]),.rx_ready({2'b11,p==1 && pop}),
            .aspm_reject(1'b0),.pm_valid(1'b0),.block_tlp(1'b0),.ack_only(1'b0),.pm_type(8'd0),
            .outstanding(outstanding[p]),.recovery_req(recover[p]),.bad_tlp(bad_tlp[p]),
            .bad_dllp(bad_dllp[p]),.replay_timeout(timeout[p]),.protocol_error(proto[p]),
            .fc_error(fc_err[p]),.overflow(overflow[p]),.framing_error(frame_err[p]),.malformed_tlp(malformed[p]));
    end

    // Every frame fits one beat. Reconstruct the finite window from EP
    // DLLPs independently of the RP credit counters. PH wraps at 1024.
    wire [31:0] msg=legacy ? line[1][39:8] : line[1][47:16];
    wire [7:0] h={msg[13:8],msg[23:22]};
    wire [11:0] d={msg[19:16],msg[31:24]};
    always @(posedge clk) if (rst_n) begin
        if (|(bad_tlp|bad_dllp|timeout|proto|fc_err|overflow|frame_err|recover|malformed))
            $fatal(1,"DL error after %0d writes",accepted);
        if (run && {active,scaled}!==4'hf) $fatal(1,"scaled FC state lost");
        if (step && (legacy ? keys[1][0] && line[1][7:0]==SDP : line[1][15:0]==SDP_TOKEN)) begin
            if ({keys[1],line[1][63:0]}!==(legacy ? {32'h81,END_K,dllp_crc(msg),msg,SDP} :
                                                    {32'b0,dllp_crc(msg),msg,SDP_TOKEN}))
                $fatal(1,"EP DLLP framing %h",msg);
            case (msg[7:0])
                ACK: acked<=int'({msg[19:16],msg[31:24]})+1;
                NAK: $fatal(1,"unexpected Nak");
                8'h40,8'hc0,8'h80: begin
                    if ({msg[15:14],msg[21:20],h,d}!=={2'd2,2'd1,8'((128+delivered)/4),12'(1024+delivered)})
                        $fatal(1,"EP FC %h at return %0d",msg,delivered);
                    if (legacy && !wrapped) begin
                        if (msg[7:0]!=8'h80 || h!=0 || d!=1920) $fatal(1,"first Gen2 P update %h",msg);
                        wrapped<=1;
                    end
                    h_limit<=h_limit+((4*int'(h)-h_limit)&1023);
                    d_limit<=int'(d);
                end
            endcase
        end
        if (ready[0][0]) begin
            if (!step || accepted>=h_limit || accepted>=d_limit)
                $fatal(1,"write %0d outside limits %0d/%0d",accepted,h_limit,d_limit);
            accepted<=accepted+1;
        end
        if (valid[1][0]) begin
            if (packets[1][1183:0]!==1184'(write_packet(delivered)) || sizes[1][10:0]!==11'd4)
                $fatal(1,"EP Posted head %0d",delivered);
            if (pop) delivered<=delivered+1;
        end
    end
    initial begin
        repeat(3) @(negedge clk);
        rst_n=1; l0=1;
        while (!(&active)) @(negedge clk);
        run=1;
        while (acked<1020 || outstanding[0] || d_limit<1919) @(negedge clk);
        repeat(16) @(negedge clk);
        if (accepted!=1020 || delivered!=895 || h_limit!=1020 || d_limit!=1919)
            $fatal(1,"three PH credits must remain unadvertised");
        stop_stream=1;
        do @(posedge clk); while (!(&paused));
        if ({line[0][255:224],line[1][255:224]}!=={2{EDS_TOKEN}}) $fatal(1,"missing EDS");
        @(negedge clk); l0=0; stop_stream=0;
        repeat(4) @(negedge clk);
        release_one=1;
        @(negedge clk); release_one=0; legacy=1;
        repeat(256) @(negedge clk);
        if (delivered!=896 || accepted!=1020) $fatal(1,"Recovery return");
        l0=1;
        while (acked<1024 || outstanding[0]) @(negedge clk);
        repeat(16) @(negedge clk);
        if (!wrapped || accepted!=1024 || delivered!=896 || h_limit!=1024 || d_limit!=1920)
            $fatal(1,"wrapped PH must admit exactly four writes");
        drain=1;
        while (delivered<1025 || acked<1025 || outstanding[0] || d_limit<2049) @(negedge clk);
        if (accepted!=1025 || h_limit!=1152 || d_limit!=2049 || |valid[1]) $fatal(1,"final balance");
        $display("PASS Gen3->Gen2 x8 PH/PD 255/1919 -> 0/1920, %0d delivered, credits left %0d/%0d",
                 delivered,h_limit-accepted,d_limit-accepted);
        $finish;
    end
    initial begin
        repeat(4000) @(posedge clk);
        $fatal(1,"timeout sent=%0d acked=%0d returned=%0d limits=%0d/%0d",accepted,acked,delivered,h_limit,d_limit);
    end
endmodule
