// Base 5.0 5.3.2.1. The Ack for a posted write becomes urgent on
// the last data beat before an 8b/10b SKP or while it is on the wire.
module tb_pm_gap #(parameter int G=1, N=8, parameter bit DURING=0, BURST=0);
    timeunit 1ns;
    timeprecision 1ps;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int LAST=1280/4-1, ARRIVAL=LAST-2-(G==2 ? 6 : N==16 ? 2 : 3)+int'(DURING);
    // At Gen1 x16, keep PM, Ack and UpdateFC competing across the SKP.
    localparam int WRITES=BURST ? 48 : 1, FIRST=ARRIVAL-(BURST ? 20 : 0);
    localparam int DEPTH=BURST ? 64 : 8;
    localparam bit [N-1:0] DLLP_K={{(N-8){1'b1}},8'h81};
    bit clk, rst_n, d3hot;
    always #(G==1 ? 8 : 4) clk=!clk;
    bit [N*32-1:0] rx_data;
    bit [N*4-1:0] rx_k;
    wire [N*32-1:0] stream, striped, line;
    wire [N*4-1:0] keys, stripe_k, line_k;
    wire dl_active, have_fc, outstanding, pm_valid, ack_only, block_tlp, aspm_reject;
    wire tx_take, pause_req, stream_paused, overflow, framing_error, bad_tlp, bad_dllp;
    wire [3:0] block_offset;
    wire [7:0] pm_type;
    wire [2:0] rx_tlp_valid;
    pcie_pm pm(.clk,.rst_n,.dl_active,.in_l0(rst_n),.tick_us(1'b0),.d3hot,
        .turn_off_seen(1'b0),.turn_off_ack(1'b0),.outstanding,.have_fc,
        .transactions_pending(1'b0),.tl_pending(1'b0),.rx_pm_l1(1'b0),.rx_pm_l23(1'b0),
        .rx_pm_ack(1'b0),.rx_pm_aspm(1'b0),.got_eios(1'b0),.idle_reached(1'b0),
        .pclk_rate(5'(G-1)),.reply_ready(1'b0),.aspm_reject,.block_tlp,.pm_valid,.ack_only,.pm_type);
    pcie_dl #(.LANES(N),.RX_DEPTH(DEPTH)) dl(
        .clk,.rst_n,.link_up(rst_n),.in_l0(rst_n),.tx_hold(1'b0),.capture_data(rst_n),
        .gen(3'(G)),.mps(3'd0),.link_width(5'(N)),.pclk_rate(5'(G-1)),.symbol_step(rst_n),
        .tx_take,.pause_req,.block_offset,.stream_paused,.tx_data(stream),.tx_k(keys),
        .rx_valid(rst_n),.block_start(1'b0),.os_boundary(1'b0),.rx_error(1'b0),.rx_data,.rx_k,
        .link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),.dl_active,.have_fc,
        .tx_valid(3'd0),.tx_tlp('0),.tx_dwords('0),.posted_cfg('0),.io_cfg('0),
        .rx_tlp_valid,.rx_ready(3'(BURST)),.pm_valid,.block_tlp,.ack_only,.aspm_reject,.pm_type,
        .outstanding,.bad_tlp,.bad_dllp,.framing_error,.overflow);
    pcie_lane_map #(.LANES(N)) stripe(.link_width(5'(N)),.lane_base(4'd0),.reversed(1'b0),
        .data_in(stream),.k_in(keys),.data_out(striped),.k_out(stripe_k));
    pcie_phy_tx #(.LANES(N)) tx(
        .clk,.rst_n,.step(rst_n),.state(pcie_pkg::L0),.gen(3'(G)),.idle('0),
        .request(pcie_pkg::OS_DATA),.force_exit(1'b0),.reset_interval(1'b0),
        .in_stream(rst_n),.stop_stream(1'b0),.stream_paused,.stream_step(tx_take),
        .block_offset,.pause_req,.link_id('0),.n_fts('0),.rates('0),.control('0),
        .pad_link('0),.pad_lane('0),.lane_id('0),.eq('0),.margin('0),.test_preset('0),
        .pattern_status('0),.jitter('0),.loop_noise('0),.modified(1'b0),.sos(1'b0),
        .seed_index('0),.disable_scramble(1'b1),.precode(1'b0),.stream_data(striped),
        .stream_k(stripe_k),.tx_data(line),.tx_k(line_k));

    function automatic bit [8*N-1:0] control(input bit [31:0] p);
        return {{(N-8){PAD}},END_K,dllp_crc(p),p,SDP};
    endfunction
    int cycle, requests, acks, skips, gap, longest;
    int received, acked, updated, at_skip, latest;
    always @(posedge clk) if (d3hot) begin
        logic [8*N-1:0] row;
        logic [N-1:0] k;
        int number, age, returned;
        if (overflow || framing_error || bad_tlp || bad_dllp) $fatal(1,"receive error");
        if (BURST && cycle==LAST+1) at_skip=updated;
        if (BURST && cycle==FIRST+WRITES && (at_skip==0 || updated<=at_skip))
            $fatal(1,"UpdateFC stalled across SKP %0d/%0d",at_skip,updated);
        // Count physical Symbol Times. An x16 DLLP ends with eight
        // PADs in the same row. Neither that row nor a SKP is Idle.
        for (int j=0;j<4;j++) begin
            for (int i=0;i<N;i++) begin
                row[8*i+:8]=line[32*i+8*j+:8];
                k[i]=line_k[4*i+j];
            end
            if ({k,row}==={DLLP_K,control(PM_L1)}) begin
                if (gap>8) $fatal(1,"PM_Enter_L1 gap %0d ST at beat %0d",gap,cycle);
                if (gap>longest) longest=gap;
                requests++; gap=0;
            end else if (k===DLLP_K && row[15:8]==ACK) begin
                number=int'({row[27:24],row[39:32]});
                // Time from the oldest unacknowledged END (row 1)
                // to this cumulative Ack's SDP (Table 3-7).
                age=4*(cycle-FIRST-acked)+j-1;
                if (!requests || row!==control(ack_packet(0,12'(number))) || number<acked ||
                    (BURST ? number>=received+int'(rx_tlp_valid[0]) || age>48 :
                             number!=0 || cycle!=(DURING ? LAST+2 : LAST)))
                    $fatal(1,"Ack %0d at beat %0d age=%0d",number,cycle,age);
                if (age>latest) latest=age;
                acked=number+1;
                acks++;
            end else if (BURST && k===DLLP_K && row[15:8]=={UPDATE,POSTED,4'b0}) begin
                returned=int'({row[21:16],row[31:30]})-DEPTH;
                if (returned<=updated || returned>received ||
                    row!==control(fc_packet(UPDATE,POSTED,12'(DEPTH+returned),16'(8*DEPTH+returned),0,0)))
                    $fatal(1,"UpdateFC-P at beat %0d returned %0d of %0d",cycle,returned,received);
                updated=returned;
            end else if (&k && row==={N{j==0 ? COM : SKP}}) begin
                if (cycle!=LAST+1 || skips!=j) $fatal(1,"SKP order");
                skips++;
            end else if ({k,row}===0) begin
                if (requests) gap++;
            end else $fatal(1,"unexpected PIPE row %h/%h",k,row);
        end
        if (BURST && rx_tlp_valid[0]) received++;
    end
    initial begin
        bit [127:0] body;
        bit [31:0] crc;
        int n;
        if (BURST && (G!=1 || N!=16)) $fatal(1,"BURST requires Gen1 x16");
        repeat(3) @(negedge clk); rst_n=1;
        for (cycle=0;cycle<=(BURST ? FIRST+WRITES+12 : LAST+5);cycle++) begin
            rx_data=0; rx_k=0;
            if (cycle>=2 && cycle<=7) begin
                rx_data[8*N-1:0]=control(fc_packet(cycle<5 ? FC1 : FC2,2'((cycle-2)%3),
                    cycle%3==1 ? 0 : 8,cycle%3==1 ? 0 : 64,0,0));
                rx_k[N-1:0]=DLLP_K;
            end
            // The single-write case keeps the write queued to isolate Ack.
            n=cycle-FIRST;
            if (n>=0 && n<WRITES) begin
                d3hot=1;
                body=request_header(MWR,64'h1000+4*64'(n),0,16'h100,0,0,1,15,0);
                body[127:96]=32'h12345678+n;
                crc=seq_crc(12'(n));
                for (int j=0;j<16;j++) crc=crc_byte(crc,body[8*j+:8]);
                rx_data[191:0]={END_K,~crc,body,n[7:0],8'd0,STP};
                rx_k[23:0]=24'h800001;
                if (N==16) begin rx_data[255:192]={8{PAD}}; rx_k[31:24]='1; end
            end
            @(negedge clk);
        end
        if (BURST) begin
            if (received!=WRITES || acked!=WRITES || updated!=WRITES || skips!=4 || gap>8)
                $fatal(1,"writes=%0d acked=%0d returned=%0d SKP=%0d gap=%0d",received,acked,updated,skips,gap);
            $display("PASS Gen1 x16 W32 %0d writes, %0d Acks max %0d ST, UpdateFC %0d, PM gap %0d ST",
                     received,acks,latest,updated,longest);
        end else begin
            if (!rx_tlp_valid[0] || acks!=1 || skips!=4 || longest!=6)
                $fatal(1,"write=%b Ack=%0d SKP symbols=%0d longest=%0d",rx_tlp_valid[0],acks,skips,longest);
            $display("PASS Gen%0d x%0d W32 Ack at beat %0d, SKP at %0d, longest PM gap %0d ST",
                     G,N,DURING ? LAST+2 : LAST,LAST+1,longest);
        end
        $finish;
    end
endmodule
