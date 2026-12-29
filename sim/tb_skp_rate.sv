// Full-rate FIFO stress, not transmitter SKP scheduling. Two Retimers
// leave one SKP per set. The local PHY removes the second set's last SKP.
module tb_skp_rate #(parameter int G=1);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    localparam int PAIRS=40, SYMBOLS=8+9*PAIRS;
    localparam logic [127:0] T2={{10{TS2_ID}},8'h08,8'(G==1 ? 2 : 6),8'd32,8'd0,8'd0,COM};
    bit clk, rst_n, rx_valid;
    always #(G==1 ? 8 : 4) clk=!clk; // 62.5 / 125 MHz
    bit [5:0] state;
    bit [31:0] rx_data;
    bit [3:0] rx_k;
    bit [2:0] rx_status;
    wire os_valid, rx_error, lane_error, buffer_fault, stream_valid, symbol_lock;
    wire [3:0] os_kind, os_tail, stream_k;
    wire [31:0] stream_data;
    pcie_phy_rx #(.LANES(1),.PIPE_WIDTH(32)) dut(
        .clk,.rst_n,.state,.gen(3'(G)),.disable_scramble(1'b1),
        .precode(1'b0),.check_pattern(1'b0),.seed_index(3'd0),.rx_valid,.rx_data_valid(1'b1),
        .rx_data,.rx_k,.rx_status,.rx_start_block(1'b0),.rx_header(2'b0),
        .active(1'b1),.link_width(5'd1),.lane_base(4'b0),.reversed(1'b0),.clear_runs(1'b0),
        .capture_data(1'b1),.framing_error(1'b0),.os_valid,.os_kind,.os_tail,.symbol_lock,
        .stream_valid,.stream_data,.stream_k,.rx_error,.lane_error,.buffer_fault);

    bit [8:0] expected[SYMBOLS];
    int received, training, pairs, tick, first_pair, last_pair;
    always @(posedge clk) if (rst_n) begin
        tick++;
        if ({rx_error,lane_error,buffer_fault}!==0)
            $fatal(1,"Gen%0d RX fault after %0d pairs, %0d symbols",G,pairs,received);
        if (os_valid) begin
            if (training<8) begin
                if ({os_kind,os_tail}!=={OS_TS2,OS_DATA}) $fatal(1,"TS2 missing");
                training++;
            end else begin
                if ({os_kind,os_tail}!=={OS_SKP,OS_SKP}) $fatal(1,"expected both SKPs");
                if (!pairs) first_pair=tick;
                last_pair=tick;
                pairs++;
            end
        end
        if (stream_valid) begin
            if (received>=SYMBOLS) $fatal(1,"extra output");
            for (int j=0;j<4;j++)
                if ({stream_k[j],stream_data[8*j+:8]}!==expected[received+j])
                    $fatal(1,"symbol %0d expected %h got %h",received+j,expected[received+j],
                           {stream_k[j],stream_data[8*j+:8]});
            received+=4;
        end
    end

    task automatic beat(input bit [31:0] data, input bit [3:0] k, input bit [2:0] status=0);
        rx_data=data; rx_k=k; rx_status=status;
        @(negedge clk);
    endtask
    initial begin
        bit [31:0] ack;
        bit [63:0] packet;
        repeat(3) @(negedge clk);
        rst_n=1; rx_valid=1; state=RC_CONFIG;
        repeat(8) for (int i=0;i<4;i++) beat(T2[32*i+:32],4'(i==0));
        state=RC_IDLE;
        repeat(2) beat(0,0);
        state=L0;
        for (int p=0;p<PAIRS;p++) begin
            ack=ack_packet(0,12'(p));
            packet={END_K,dllp_crc(ack),ack,SDP};
            // Eight initial Idles and one Idle after each DLLP stay zero.
            for (int j=0;j<8;j++) expected[8+9*p+j]={j==0 || j==7,packet[8*j+:8]};
            beat({SDP,COM,SKP,COM},4'hf,3'b010);
            beat(ack,0);
            beat({8'h00,END_K,packet[55:40]},4'b0100);
        end
        rx_valid=0;
        // Keep capture enabled through the queued loss of symbol lock.
        repeat(24) @(negedge clk);
        if (symbol_lock!==0 || training!=8 || pairs!=PAIRS || received!=SYMBOLS ||
            last_pair-first_pair!=3*(PAIRS-1))
            $fatal(1,"Gen%0d TS2=%0d pairs=%0d span=%0d symbols=%0d lock=%b",
                   G,training,pairs,last_pair-first_pair,received,symbol_lock);
        $display("PASS Gen%0d x1 W32 full rate, %0d SKP pairs, %0d symbols",G,pairs,received);
        $finish;
    end
endmodule
