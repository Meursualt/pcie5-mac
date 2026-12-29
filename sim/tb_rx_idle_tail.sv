// PIPE 5.1 section 9.4. Drain the Gen1 elastic buffer on two lanes
// with opposite RxDataValid phases. W8 uses 500 MHz, W16/W32 use 250.
module tb_rx_idle_tail #(parameter int W=8, LEAD=0);
    import pcie_pkg::*;
    localparam int B=W/8, R=W==32 ? 4 : 2;
    bit clk, rst_n;
    always #(W==8 ? 1 : 2) clk=!clk;
    bit [5:0] state, rx_status;
    wire [1:0] buffer_fault, lane_error;
    bit [1:0] rx_valid, rx_data_valid;
    bit [2*B-1:0] rx_k;
    bit [2*W-1:0] rx_data;
    wire [1:0] os_valid, loop_end;
    wire [7:0] os_kind, os_tail, run;
    wire [159:0] last_ts;
    wire [2*W-1:0] stream_data;
    wire stream_valid, rx_error;
    pcie_phy_rx #(.LANES(2),.PIPE_WIDTH(W)) rx(
        .clk,.rst_n,.state,.gen(3'd1),.disable_scramble(1'b1),.precode(1'b0),
        .check_pattern(1'b0),.seed_index(6'b0),.rx_valid,.rx_data_valid,
        .rx_data,.rx_k,.rx_start_block(2'b0),.rx_header(4'b0),.rx_status,.buffer_fault,.lane_error,
        .active(2'b11),.link_width(5'd2),.lane_base(4'b0),.reversed(1'b0),.clear_runs(1'b0),
        .capture_data(state==RC_CONFIG || state==RC_IDLE || state==L0),
        .framing_error(1'b0),.os_valid,.os_kind,.os_tail,.run,.last_ts,.loop_end,.stream_valid,.stream_data,.rx_error);

    task automatic pair(input bit [W-1:0] lo, hi, input bit [B-1:0] k=0);
        rx_data={hi,lo};
        rx_k={2{k}};
        rx_data_valid=1;
        @(negedge clk); rx_data_valid=0;
        repeat(R/2-1) @(negedge clk);
        rx_data_valid=2;
        @(negedge clk); rx_data_valid=0;
        repeat(R/2-1) @(negedge clk);
    endtask
    // A straddling EIOS can leave data before COM and garbage after IDL.
    // The trailing bytes would form an extra word with the earlier prefix.
    task automatic close_stream;
        localparam logic [63:0] WIRE_BYTES=64'he7e7e7e77c7c7cbc<<(LEAD*8);
        for (int j=0;j<LEAD+4;j+=B)
            pair(WIRE_BYTES[8*j+:W],WIRE_BYTES[8*j+:W],B'((8'hf<<LEAD)>>j));
    endtask
    bit final_word;
    task automatic eios;
        for (int j=0;j<32;j+=W) begin
            final_word=j+W==32;
            pair(W'(32'h7c7c7cbc>>j),W'(32'h7c7c7cbc>>j),'1);
        end
    endtask
    localparam logic [127:0] TS={{10{TS2_ID}},8'd0,8'd2,8'd32,8'd0,8'd0,COM};
    localparam logic [127:0] LANE1=TS | 128'h10000;
    int words;
    bit [1:0] seen, joined;
    always @(posedge clk) if (rst_n) begin
        if ({rx_error,lane_error,buffer_fault}!==5'b0) $fatal(1,"unexpected RX fault");
        if (stream_valid) begin
            if (stream_data!==(words<8/B ? '0 : {B{16'hcdab}})) $fatal(1,"data %h",stream_data);
            words<=words+1;
        end
        for (int i=0;i<2;i++) begin
            if (state==L0 && os_valid[i]) begin
                if (seen[i] || os_kind[4*i+:4]!=OS_EIOS) $fatal(1,"post-EIOS event lane %0d",i);
                seen[i]<=1;
            end
            if (state==RC_LOCK && os_valid[i] && os_kind[4*i+:4]==OS_TS2 &&
                (W<32 || os_tail[4*i+:4]==OS_EIOS)) joined[i]<=1;
        end
        if (state==LB_ACTIVE && loop_end!==(final_word ? rx_data_valid : 2'b00))
            $fatal(1,"misplaced Loopback exit %b",loop_end);
    end
    initial begin
        repeat(3) @(negedge clk);
        rst_n=1;
        state=RC_CONFIG;
        rx_valid=3;
        for (int j=0;j<128;j+=W) pair(TS[j+:W],LANE1[j+:W],B'(j==0));
        state=RC_IDLE;
        repeat(8/B) pair(0,0);
        state=L0;
        pair({B{8'hab}},{B{8'hcd}});
        repeat(2) @(negedge clk);
        close_stream();
        repeat(2) @(negedge clk);
        if (words!=8/B+1 || seen!=3) $fatal(1,"drained %0d words, EIOS lanes %b",words,seen);
        // Hold L0 to isolate tail filtering from the LTSSM. Garbage
        // mimics a second EIOS with overflow and underflow indications.
        rx_status={3'b101,3'b110};
        eios();
        rx_status=0;
        rx_valid=0;
        @(negedge clk);
        rx_valid=3;
        // Offset 1 puts the last TS2 byte and COM IDL IDL in one W32
        // beat. Both the trailing event and the new Link Number must survive.
        state=RC_LOCK;
        for (int j=0;j<192;j+=W)
            pair(W'(({24'b0,32'h7c7c7cbc,TS|128'h0700,8'd0})>>j),
                 W'(({24'b0,32'h7c7c7cbc,LANE1|128'h0700,8'd0})>>j),B'(24'h1e0002>>(j/8)));
        if (joined!=3 || run!==0 || last_ts[15:8]!==7 || last_ts[95:88]!==7)
            $fatal(1,"TS2 after relock %b %h",joined,last_ts);
        rx_valid=0;
        @(negedge clk);
        rx_valid=3;
        state=LB_ACTIVE;
        eios();
        $display("PASS Gen1 x2 W%0d offset %0d, ignored tail, TS2 after relock, Loopback exit",W,LEAD);
        $finish;
    end
endmodule
