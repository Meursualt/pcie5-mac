// Base 5.0 pp. 281-282. A coefficient reply repeats the preset field
// of the preceding transmitted TS1, even after a preset rejection.
module tb_eq_coeff_reply #(parameter bit ROOT=0);
    import pcie_pkg::*;
    localparam logic [1:0] EC=ROOT ? 2 : 3;
    localparam logic [17:0] P7={6'd8,6'd28,6'd4}, P6={6'd0,6'd35,6'd5},
                            FIR={6'd7,6'd30,6'd3}, BAD={6'd7,6'd29,6'd3};
    bit clk, rst_n;
    bit [2:0] gen=1, target;
    bit [5:0] state=DET_QUIET;
    bit [1:0] rx;
    bit [79:0] ts[0:1];
    wire [17:0] taps[0:1];
    wire [79:0] out_ts[0:1];
    wire [61:0] fields;
    wire [63:0] tx_data;
    wire [3:0] tx_header, sent, block_offset;
    wire configuring=state==RC_CONFIG;
    wire idle=state==DET_QUIET || configuring || state==RC_SPEED;
    wire tx_ts1=!idle && block_offset==0 && sent==OS_TS1;
    always #1 clk=!clk;

    pcie_phy_tx #(.LANES(2)) tx(
        .clk,.rst_n,.state,.gen,.step(!idle),.idle({2{idle}}),.request(pcie_pkg::OS_TS1),
        .force_exit(1'b0),.reset_interval(1'b0),.in_stream(1'b0),.stop_stream(1'b0),
        .stream_paused(1'b0),.link_id(8'd0),.lane_id(16'h0100),.n_fts(8'd16),
        .rates(8'h3e),.control(8'd0),.pad_link(2'b0),.pad_lane(2'b0),.eq(fields),
        .margin(30'd0),.test_preset(8'd0),.pattern_status(16'd0),.jitter(2'b0),
        .loop_noise(2'b0),.modified(1'b0),.sos(1'b0),.seed_index(6'o10),
        .disable_scramble(1'b0),.precode(1'b0),.stream_data(64'd0),.stream_k(8'd0),
        .sent,.block_offset,.tx_data,.tx_header);

    for (genvar i=0;i<2;i++) begin : lane
        wire [79:0] last;
        wire [3:0] run;
        wire ts2;
        pcie_ts_watch watch(
            .clk,.rst_n,.state,.clear(state==pcie_pkg::RC_SPEED),.legacy(gen<3),.check_retimers(1'b0),
            .os_valid(rx[i]),.inverted(1'b0),.pad_link(1'b0),.pad_lane(1'b0),
            .os_kind(configuring ? pcie_pkg::OS_TS2 : pcie_pkg::OS_TS1),
            .ts(ts[i]),.keep(4'b0),.run,.ts2,.last);
        pcie_equalizer #(.ROOT_PORT(ROOT)) tuner(
            .clk,.rst_n,.state,.active(1'b1),.gen,.proposed_gen(target),
            .taps_ready(1'b1),.preset_gen(configuring && run>=8 ? target : 3'b0),
            .pclk_rate(5'(gen-1)),.tx_precode(1'b0),.select_deemphasis(1'b0),
            .test_preset(4'd4),.preset_taps(198'b0),.local_limits(12'b0),
            .ts(last),.ts2,.run,.rx_ts1(rx[i] && !configuring),.tx_ts1,
            .eval_done(1'b0),.eval_good(1'b0),.request_eq(1'b0),.preset_exchange(1'b0),
            .restore_eq(1'b0),.restart_eq(1'b0),.eq(fields[31*i+:31]),.deemph(taps[i]));

        // Decode the serialized PIPE output, including the EIEOS gap.
        wire [31:0] raw=tx_data[32*i+:32], plain;
        wire [1:0] header=tx_header[2*i+:2];
        pcie_lane_codec #(.RX(1)) decode(
            .shortened('0),.clk,.rst_n,.idle,.step(!idle),.gen,.seed_index(3'(i)),.disable_scramble(1'b0),
            .precode(1'b0),.start_block(|header),.header,.data_k(4'd0),.data_in(raw),
            .controls({4'd0,raw}),.clear_parity(idle),.skp_check(4'b0),.data_out(plain));
        pcie_os_rx parse(.shortened('0),.extended(1'b0),.clk,.rst_n,.idle,.step(!idle),.symbol_error(1'b0),.gen,
            .start_block(|header),.header,.data_in(plain),.raw,.data_k(4'b0),.ts(out_ts[i]));
    end

    function automatic logic [79:0] req(input bit use_preset, input bit [3:0] p, input bit [17:0] c);
        req='0;
        req[55:48]={use_preset,p,1'b0,EC};
        {req[77:72],req[69:64],req[61:56]}=c;
        req[79]=^req[78:48];
    endfunction

    // Lane 0 qualifies before the next TX block, lane 1 on its first beat.
    task automatic pair(input logic [79:0] a,b);
        ts[0]=a; ts[1]=b; ts[1][16]=1;
        repeat(2) begin
            @(negedge clk); rx=1;
            @(negedge clk); rx=0;
            @(negedge clk); rx=2;
            @(negedge clk); rx=0;
        end
    endtask
    task automatic check(input bit i, reject, input bit [3:0] p, input bit [17:0] echo, actual);
        logic [79:0] t;
        t=out_ts[i];
        if ({t[7:0],t[78],t[54:51],t[77:72],t[69:64],t[61:56],taps[i]}!=={TS1,reject,p,echo,actual})
            $fatal(1,"RP=%b Gen%0d lane%0d wanted preset %0d got %0d reject=%b taps=%h",
                   ROOT,gen,i,p,t[54:51],t[78],taps[i]);
    endtask
    task automatic hold_request;
        repeat(64<<(gen-1)) @(negedge clk);
        do repeat(4) @(negedge clk); while (out_ts[0][7:0]!=TS1);
    endtask

    initial begin
        repeat(2) @(negedge clk); rst_n=1;
        for (int g=3;g<=5;g++) begin
            target=3'(g); state=RC_CONFIG;
            ts[0]=0; ts[1]=0;
            ts[0][gen<3 ? 48 : 56 +: 8]={1'b1,4'd5,3'd0};
            ts[1][gen<3 ? 48 : 56 +: 8]={1'b1,4'd8,3'd0};
            rx=3; repeat(8) @(negedge clk); rx=0; @(negedge clk);
            state=RC_SPEED; gen=target; repeat(2) @(negedge clk);
            state=EQ1; repeat(8) @(negedge clk);
            if (!ROOT) begin state=EQ2; repeat(8) @(negedge clk); end
            state=ROOT ? EQ2 : EQ3;
            pair(req(0,1,FIR),req(0,2,FIR)); hold_request();
            check(0,0,ROOT && g==3 ? 4 : 5,FIR,FIR);
            check(1,0,ROOT && g==3 ? 4 : 8,FIR,FIR);
            pair(req(1,7,0),req(1,6,0)); hold_request();
            check(0,0,7,P7,P7); check(1,0,6,P6,P6);
            if (g==5) begin
                // Only the last two requests were decoded before the peer
                // timed out. The two EIEOS blocks delay our first reply.
                do repeat(4) @(negedge clk); while (sent!=OS_EIEOS);
                repeat(32*4) @(negedge clk);
                pair(req(1,11,0),req(1,12,0));
                if (sent!=OS_EIEOS) $fatal(1,"missed EIEOS pair");
                pair(req(0,1,BAD),req(0,2,BAD));
                if (!tx_ts1) $fatal(1,"expected first TS1 after EIEOS");
                repeat(4) @(negedge clk);
                check(0,1,7,BAD,P7); check(1,1,12,P6,P6);
                hold_request();
                check(0,1,7,BAD,P7); check(1,1,12,BAD,P6);
            end
            pair(req(1,13,0),req(1,14,0)); hold_request();
            check(0,1,13,P7,P7); check(1,1,14,P6,P6);
            pair(req(0,1,BAD),req(0,2,FIR)); hold_request();
            check(0,1,13,BAD,P7); check(1,0,14,FIR,FIR);
            pair(req(0,3,FIR),req(1,7,0)); hold_request();
            check(0,0,13,FIR,FIR); check(1,0,7,P7,P7);
            state=RC_LOCK; repeat(8) @(negedge clk);
            check(0,0,7,FIR,FIR); check(1,0,7,P7,P7);
            $display("PASS RP=%b Gen%0d serialized coefficient replies across two skewed lanes",ROOT,g);
        end
        $finish;
    end
    initial #90000 $fatal(1,"timeout Gen%0d",gen);
endmodule
