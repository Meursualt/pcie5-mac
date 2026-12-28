// Valid TS blocks can arrive before EIEOS. Exercise each lane
// independently, then drop one sync header in an active data stream.
module tb_alignment #(parameter int W=32);
    import pcie_pkg::*;
    localparam int B=W/8, BEATS=128/W;
    bit clk, rst_n, step, start;
    bit [2:0] gen;
    bit [5:0] state;
    bit [3:0] kind[2];
    bit [1:0] broken;
    bit [5:0] status;
    int index, received, reported;
    wire [3:0] headers;
    wire [2*W-1:0] data, decoded;
    wire [7:0] run;
    wire [1:0] align_control, lane_error;
    wire rx_error, valid, block_start;
    always #5 clk=!clk;
    for (genvar i=0;i<2;i++) begin : lane
        wire [127:0] symbols;
        wire [1:0] header=kind[i]==OS_DATA ? HDR_DATA : HDR_OS;
        wire [W-1:0] plain=kind[i]==OS_DATA ? {B{8'(i+1)}} : symbols[W*index+:W];
        assign headers[2*i+:2]=broken[i] ? 2'b11 : header;
        pcie_os_tx os(.gen,.kind(kind[i]),.link_id(8'd0),.lane_id(8'(i)),.n_fts(8'd32),
            .rates(8'h3e),.control(8'd0),.pad_link(1'b0),.pad_lane(1'b0),.eq(31'd0),
            .lfsr(23'd0),.parity(1'b0),.after_data(1'b0),.margin(15'd0),.symbols);
        pcie_lane_codec #(.PIPE_WIDTH(W)) tx(.clear_parity(1'b0),.clk,.rst_n,.step,.gen,.idle(1'b0),
            .seed_index(3'(i)),.disable_scramble(1'b0),.precode(gen==5),.start_block(start),
            .header,.data_k({B{1'b0}}),.data_in(plain),.data_out(data[W*i+:W]),
            .skp_check(4'b0),.controls(header==HDR_DATA ? '0 : {B'(0),plain}));
    end
    pcie_phy_rx #(.LANES(2),.PIPE_WIDTH(W)) rx(.clk,.rst_n,.state,.gen,.disable_scramble(1'b0),
        .precode(gen==5),.check_pattern(1'b0),.seed_index({3'd1,3'd0}),.rx_valid(2'b11),
        .rx_data_valid({2{step}}),.rx_start_block({2{start}}),.rx_elec_idle(2'd0),.rx_header(headers),
        .rx_status(status),.rx_data(data),.rx_k({2*B{1'b0}}),.active(2'b11),.link_width(5'd2),
        .lane_base(4'd0),.reversed(1'b0),.clear_runs(1'b0),.capture_data(1'b1),.framing_error(1'b0),.run,
        .lane_error,.block_align_control(align_control),.stream_valid(valid),
        .block_start,.rx_error,.stream_data(decoded));
    always @(posedge clk) if (rst_n) begin
        if (rx_error) begin
            if (lane_error!==2'b10) $fatal(1,"header error attribution %b",lane_error);
            reported++;
        end
        if (valid) begin
            if (state!=L0 || block_start!==(received%BEATS==0) || decoded!=={B{16'h0201}})
                $fatal(1,"unexpected data %h state %d",decoded,state);
            received++;
        end
    end
    task automatic send_block(input logic [3:0] left, right, input logic [1:0] corrupt=0,
                              input int fault=-1, input bit gap=1);
        kind[0]=left; kind[1]=right; broken=corrupt;
        for (int j=0;j<BEATS;j++) begin
            start=j==0; step=1; index=j;
            status=j==fault ? 6'b100_000 : 0;
            @(negedge clk);
            if (j==0 && fault==0 && run!==8'h88)
                $fatal(1,"Gen%0d next error masked a completed TS1, run=%h",gen,run);
        end
        start=0; step=0; broken=0; status=0;
        if (gap) @(negedge clk);
    endtask
    task automatic train;
        repeat(gen==5 ? 2 : 1) send_block(OS_EIEOS,OS_EIEOS);
        repeat(8) send_block(OS_TS1,OS_TS1);
        if (run!=8'h88 || align_control!=3) $fatal(1,"EIEOS qualification");
        state=RC_CONFIG;
        repeat(8) send_block(OS_TS2,OS_TS2);
        state=RC_IDLE; send_block(OS_SDS,OS_SDS);
        if (align_control) $fatal(1,"SDS failed to lock lanes");
        state=L0; send_block(OS_DATA,OS_DATA);
    endtask
    initial begin
        for (int g=3;g<=5;g++) begin
            gen=g; state=CFG_IDLE; rst_n=0; reported=0; received=0;
            repeat(3) @(negedge clk); rst_n=1;
            // An earlier exit outside Recovery does not cover a later entry.
            send_block(OS_EIEOS,OS_EIEOS);
            state=RC_LOCK;
            repeat(gen==5 ? 2 : 1) send_block(OS_EIEOS,OS_FTS);
            repeat(8) send_block(OS_TS1,OS_TS1);
            if (run!==8'h08) $fatal(1,"Gen%0d TS before lane EIEOS %h",gen,run);
            // Fault only the second lane. The next clean TS must
            // restart its run while the first lane stays qualified.
            repeat(gen==5 ? 2 : 1) send_block(OS_EIEOS,OS_EIEOS);
            repeat(7) send_block(OS_TS1,OS_TS1);
            send_block(OS_TS1,OS_TS1,0,-1,0);
            for (int beat=0;beat<BEATS;beat++) begin
                send_block(OS_TS1,OS_TS1,0,beat);
                if (run!==8'h08) $fatal(1,"Gen%0d bad TS1 counted at beat %0d",gen,beat);
                send_block(OS_TS1,OS_TS1);
                if (run!==8'h18) $fatal(1,"first clean TS1 after fault");
            end
            train();
            if (received!=BEATS) $fatal(1,"initial stream");
            send_block(OS_DATA,OS_DATA,2);
            if (reported!=1 || align_control!=3) $fatal(1,"header failed to unlock both lanes");
            state=RC_EXIT; send_block(OS_DATA,OS_DATA);
            if (received!=BEATS) $fatal(1,"data leaked after sync error");
            state=RC_LOCK;
            repeat(8) send_block(OS_TS2,OS_TS2);
            if (run!=0) $fatal(1,"TS accepted without fresh EIEOS");
            send_block(OS_SDS,OS_SDS); send_block(OS_DATA,OS_DATA);
            if (align_control!=3 || received!=BEATS) $fatal(1,"premature SDS accepted");
            train();
            if (received!=2*BEATS || reported!=1) $fatal(1,"recovered stream");
            // An L0 exit set that itself triggered Recovery is allowed.
            send_block(OS_EIEOS,OS_EIEOS);
            state=RC_EXIT;
            if (gen==5) send_block(OS_EIEOS,OS_EIEOS);
            state=RC_LOCK;
            repeat(8) send_block(OS_TS1,OS_TS1);
            if (run!==8'h88) $fatal(1,"ignored L0 EIEOS on entry");
        end
        $display("PASS block alignment: each lane waits for EIEOS, bad header stops traffic until new SDS, W%0d",W);
        $finish;
    end
endmodule
