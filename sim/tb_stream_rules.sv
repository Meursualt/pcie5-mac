// Inject block transitions on four independent, scrambled wire lanes.
// Observe exactly what reached the receive framer after lane alignment.
module tb_stream_rules;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    bit clk, rst_n, strobe, start;
    bit [1:0] hdr;
    bit [127:0] plain;
    bit [2:0] gen=5;
    bit [5:0] state=L0;
    bit [11:0] rx_status;
    wire [3:0] lane_error, block_align_control;
    wire [127:0] line_data, stream;
    wire [15:0] stream_k;
    wire valid, block_start, os_boundary, rx_error, framing_error, stream_end;
    wire [3:0] framing_lane;
    wire receiving, interrupted, tv, corrupt, ack_valid;
    wire [11:0] number;
    wire [31:0] ack_dllp;
    int errors, markers, streams, naks;
    bit [3:0] faulty;
    always #5 clk=!clk;
    for (genvar i=0;i<4;i++) begin : src
        pcie_lane_codec codec(.shortened('0),.clear_parity(1'b0),.clk,.rst_n,.idle(1'b0),.step(strobe),.gen,
            .seed_index(3'(i)),.disable_scramble(1'b0),.precode(1'b0),.start_block(start),
            .header(hdr),.data_k(4'd0),.data_in(plain[32*i+:32]),
            .controls(hdr==HDR_DATA ? '0 : {4'b0,plain[32*i+:32]}),.data_out(line_data[32*i+:32]));
    end
    pcie_phy_rx rx(.clk,.rst_n,.gen,.state,.disable_scramble(1'b0),
        .precode(1'b0),.check_pattern(1'b0),.seed_index({3'd3,3'd2,3'd1,3'd0}),
        .rx_valid(4'hf),.rx_data_valid({4{strobe}}),.rx_start_block({4{start}}),
        .rx_header({4{hdr}}),.rx_status,.rx_data(line_data),.lane_error,
        .rx_k(16'd0),.active(4'hf),.link_width(5'd4),.lane_base(4'd0),.reversed(1'b0),
        .clear_runs(1'b0),.capture_data(rst_n && (state==L0 || state==RC_IDLE || state==RC_LOCK)),
        .stream_data(stream),.stream_k,.framing_error,.block_align_control,
        .stream_valid(valid),.block_start,.os_boundary,.rx_error);
    pcie_rx_framer parse(.clk,.rst_n,.clear(rx_error),.legacy(1'b0),.link_width(5'd4),
        .valid,.block_start,.os_boundary,.data(stream),.data_k(stream_k),
        .framing_error,.stream_end,.framing_lane,.tlp_valid(tv),.bad_tlp(corrupt),
        .seq(number),.receiving_tlp(receiving),.interrupted_tlp(interrupted));
    pcie_sequence_rx sequence_check(.clk,.rst_n,.merge_ack(1'b0),.link_up(rst_n),
        .receiver_error((rx_error && receiving) || interrupted),.ack_grant(ack_valid),
        .valid(tv),.corrupt,.seq(number),.ack_valid,.ack_dllp);
    always @(posedge clk) begin
        if (!rst_n) begin errors=0; markers=0; streams=0; faulty=0; naks=0; end
        else begin
            if (tv) $fatal(1,"unterminated TLP delivered");
            if (ack_valid) begin
                if (ack_dllp!==ack_packet(1,12'hfff)) $fatal(1,"wrong NAK after interruption");
                naks++;
            end
            if (framing_error || rx_error) errors++;
            faulty|=framing_lane;
            if (os_boundary) markers++;
            if (stream_end) streams++;
        end
    end
    localparam logic [127:0] START={ {15{8'h87}},8'he1 };
    localparam logic [127:0] SKIPS={32'h000000e1,{12{8'h99}}};
    localparam logic [127:0] EXIT={2{64'hffffffff00000000}};
    task automatic emit(input logic [1:0] sync, input logic [127:0] os, input bit eds,
                        input logic [31:0] first=0);
        for (int j=0;j<4;j++) begin
            strobe=1; start=j==0; hdr=start ? sync : 0;
            plain={4{os[j*32+:32]}};
            if (j==0 && first!=0)
                for (int lane=0;lane<4;lane++) plain[32*lane+:8]=first[8*lane+:8];
            if (eds && j==3) begin
                plain[31:24]=8'h1f; plain[63:56]=8'h80;
                plain[95:88]=8'h90; plain[127:120]=8'h00;
            end
            @(negedge clk);
        end
        strobe=0; start=0;
    endtask
    task automatic begin_stream;
        rst_n=0; repeat(2) @(negedge clk); rst_n=1;
        if (state==RC_IDLE) repeat(2) emit(HDR_OS,EXIT,0);
        emit(HDR_OS,START,0);
    endtask
    task automatic check(input int err, count, endings, wanted_naks=0);
        repeat(4) @(negedge clk);
        if (naks!=wanted_naks) $fatal(1,"expected %0d NAKs, got %0d",wanted_naks,naks);
        if (errors!=err || markers!=count || streams!=endings)
            $fatal(1,"errors=%0d markers=%0d endings=%0d expected %0d/%0d/%0d",
                errors,markers,streams,err,count,endings);
    endtask
    initial begin
        begin_stream();
        emit(HDR_DATA,0,1); emit(HDR_OS,SKIPS,0); emit(HDR_DATA,0,1);
        emit(HDR_OS,EXIT,0); emit(HDR_OS,EXIT,0);
        check(0,2,2);
        begin_stream();
        emit(HDR_OS,SKIPS,0);
        check(1,1,0);
        begin_stream();
        emit(HDR_DATA,0,0); emit(HDR_OS,EXIT,0);
        check(1,1,0);
        // A marker without EDS is always a framing error. Only an
        // interruption of an open TLP also requests a data-link retry.
        begin_stream();
        emit(HDR_DATA,0,0,stp_token(37,0));
        plain='1;
        check(0,0,0);
        if (!receiving) $fatal(1,"PIPE pause dropped open TLP");
        emit(HDR_OS,SKIPS,0);
        check(1,1,0,1);
        emit(HDR_DATA,0,0);
        check(1,1,0,1);
        begin_stream();
        emit(HDR_DATA,0,0,stp_token(37,0)^32'h00100000);
        check(1,0,0);
        begin_stream();
        emit(HDR_DATA,0,1); emit(HDR_OS,SKIPS,0); emit(HDR_OS,SKIPS,0);
        check(1,2,1);
        begin_stream();
        emit(HDR_DATA,0,1); emit(HDR_DATA,0,0);
        check(1,0,1);
        if (faulty!=15) $fatal(1,"missing OS lane record");
        if (block_align_control!==15) $fatal(1,"framing error did not release alignment");
        emit(HDR_DATA,0,0);
        if (valid || block_align_control!==15) $fatal(1,"data after framing error without SDS");
        check(1,0,1);
        begin_stream();
        hdr=HDR_DATA; start=1; strobe=1; plain=0;
        plain[64+:8]=8'h0f;
        @(negedge clk); strobe=0; start=0;
        check(1,0,0);
        if (faulty!=4) $fatal(1,"IDL lane record");
        state=RC_LOCK;
        rst_n=0; repeat(2) @(negedge clk); rst_n=1;
        emit(HDR_OS,EXIT ^ 128'h01000000,0);
        emit(HDR_OS,EXIT,0);
        check(0,0,0);
        state=RC_IDLE;
        begin_stream();
        emit(2'b11,0,0);
        check(1,0,0);
        gen=1; state=POLL_CONFIG;
        plain=0; strobe=1; rx_status[3+:3]=3'b100;
        @(negedge clk);
        if (rx_error || |lane_error) $fatal(1,"Polling error reported");
        state=CFG_WIDTH_START; @(negedge clk);
        if (!rx_error || lane_error!=2) $fatal(1,"Configuration decoder error");
        $display("PASS stream transitions, interrupted TLP NAK, IDL lanes, ordered sets and state-specific receiver errors");
        $finish;
    end
endmodule
