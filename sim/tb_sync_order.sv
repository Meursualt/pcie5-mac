// Data and a bad Sync Header can reach different PIPE lanes on different beats.
// Drive one nullified TLP, its replacement, an ACK and EDS in a Gen5 block.
module tb_sync_order;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    bit clk, rst_n;
    bit [4:0] width;
    bit [15:0] step, first;
    bit [31:0] headers;
    bit [47:0] status;
    bit [511:0] wire_data;
    wire [15:0] active=16'((1<<width)-1), lane_error, align_control;
    wire [511:0] data;
    wire [63:0] data_k;
    wire [3:0] tv, corrupt, accept;
    wire [7:0] dv;
    wire [255:0] dllp;
    wire [47:0] seq;
    wire [43:0] sizes;
    wire [31:0] ack;
    wire valid, block_start, os_boundary, rx_error, framing_error, stream_end;
    wire receiving, interrupted, ack_valid, bad_dllp;
    always #5 clk=!clk;

    pcie_phy_rx #(.LANES(16)) rx(.clk,.rst_n,.state(pcie_pkg::L0),.gen(3'd5),
        .disable_scramble(1'b0),.precode(1'b0),.check_pattern(1'b0),.seed_index(48'd0),
        .rx_valid(active),.rx_data_valid(step),.rx_start_block(first),.rx_elec_idle(16'd0),
        .rx_header(headers),.rx_status(status),.rx_data(wire_data),.rx_k(64'd0),.active,
        .link_width(width),.lane_base(4'd0),.reversed(1'b0),.clear_runs(1'b0),.capture_data(rst_n),
        .framing_error,.lane_error,.block_align_control(align_control),.stream_valid(valid),
        .block_start,.os_boundary,.rx_error,.stream_data(data),.stream_k(data_k));
    pcie_rx_framer #(.LANES(16)) framer(.clk,.rst_n,.clear(rx_error),.legacy(1'b0),
        .link_width(width),.valid,.block_start,.os_boundary,.data,.data_k,.tlp_valid(tv),
        .bad_tlp(corrupt),.seq,.dwords(sizes),.dllp_valid(dv),.dllp,.bad_dllp,.framing_error,
        .stream_end,.receiving_tlp(receiving),.interrupted_tlp(interrupted));
    pcie_sequence_rx #(.NT(4)) check_seq(.clk,.rst_n,.link_up(rst_n),
        .receiver_error((rx_error && receiving) || interrupted),.ack_grant(ack_valid),
        .valid(tv),.corrupt,.seq,.accept,.ack_valid,.ack_dllp(ack));

    // Advance the lane scrambler past SDS and all prior words.
    function automatic logic [31:0] mask(input int word_no);
        logic [22:0] q;
        q=23'hffff;
        for (int b=0;b<32*(word_no+1);b++) begin
            mask[b%32]=q[22];
            q=(q<<1) ^ (q[22] ? 23'h210125 : 0);
        end
    endfunction

    localparam logic [127:0] SDS5={{15{8'h87}},8'he1};
    localparam logic [31:0] ACK0=32'd0;
    localparam logic [127:0] EXIT5={2{64'hffffffff00000000}};
    bit [4095:0] block;
    bit partial, early;
    task automatic packet(input int pos, length, input bit cancel);
        logic [31:0] crc;
        block[pos*8+:32]=stp_token(11'(length),0);
        block[(pos+4)*8+:32]=cancel ? 32'h01000000 : partial ? 32'h14000040 : 32'h10000040;
        crc=seq_crc(0);
        for (int i=4;i<4*length-4;i++) crc=crc_byte(crc,block[(pos+i)*8+:8]);
        block[(pos+4*length-4)*8+:32]=cancel ? crc : ~crc;
        if (cancel) block[(pos+4*length)*8+:32]=EDB_TOKEN;
    endtask

    int packets, controls, errors, ends, naks, beats, markers, cases, failures;
    bit [15:0] lanes;
    always @(posedge clk) if (rst_n) begin
        if (valid) beats++;
        if (stream_end) ends++;
        if (os_boundary) markers++;
        if (rx_error) begin
            errors++;
            if (beats!=4) early=1;
        end
        if (framing_error) $fatal(1,"unexpected framer error");
        lanes|=lane_error;
        if (ack_valid && ack[7:0]==NAK) naks++;
        if (tv) begin
            if (tv!==1 || accept!==1 || seq[11:0]!==0 || sizes[10:0]!==(partial ? 23 : 19))
                $fatal(1,"delivered wrong TLP");
            packets++;
        end
        if (dv) begin
            if (dv!==1 || dllp[31:0]!==ACK0) $fatal(1,"delivered wrong DLLP");
            controls++;
        end
        if (bad_dllp || |corrupt) $fatal(1,"CRC error");
    end

    task automatic run(input int n, skew, input bit [15:0] faults,
                       input bit [1:0] sync, input bit eds, open, report=0);
        int j, bytes;
        bit bad;
        bad=|faults; partial=open; cases++;
        rst_n=0; width=n; step=0; first=0;
        repeat(2) @(negedge clk);
        packets=0; controls=0; errors=0; ends=0; naks=0; beats=0; markers=0; lanes=0; early=0;
        bytes=16*n; block=0;
        packet(bytes-128,5,1);
        packet(bytes-96,open ? 25 : 21,0);
        if (!open) block[(bytes-12)*8+:64]={dllp_crc(ACK0),ACK0,SDP_TOKEN};
        if (eds) block[(bytes-4)*8+:32]=EDS_TOKEN;
        rst_n=1;
        for (int t=0;t<12+skew;t++) begin
            step=0; first=0; headers=0; status=0; wire_data=0;
            for (int i=0;i<n;i++) begin
                j=t-(i==0 ? 0 : skew);
                if (j>=0 && j<12) begin
                    step[i]=1; first[i]=j%4==0;
                    if (j<4) begin
                        headers[2*i+:2]=HDR_OS;
                        wire_data[32*i+:32]=SDS5[32*j+:32];
                    end else if (j>=8 && eds) begin
                        headers[2*i+:2]=HDR_OS;
                        wire_data[32*i+:32]=EXIT5[32*(j-8)+:32];
                    end else begin
                        headers[2*i+:2]=HDR_DATA;
                        for (int b=0;b<4;b++)
                            wire_data[32*i+8*b+:8]=block[8*((4*(j-4)+b)*n+i)+:8];
                        wire_data[32*i+:32]^=mask(j);
                    end
                    if (j==8 && faults[i]) begin
                        headers[2*i+:2]=sync;
                        status[3*i+2]=report;
                    end
                end
            end
            @(negedge clk);
        end
        first=0; step=0;
        repeat(5) @(negedge clk);
        if (beats!=(bad || eds ? 4 : 8) || packets!=!(open && bad) || controls!=!open ||
            early || errors!=bad || ends!=eds || markers!=(eds && !bad) || naks!=(open && bad) ||
            lanes!==faults || align_control!=={16{bad || eds}}) begin
            failures++;
            $display("x%0d skew=%0d sync=%b EDS=%b open=%b status=%b faults=%h got beats=%0d TLP=%0d ACK=%0d EDS=%0d errors=%0d NAK=%0d lanes=%h",
                     n,skew,sync,eds,open,report,faults,beats,packets,controls,ends,errors,naks,lanes);
        end
    endtask

    initial begin
        for (int n=8;n<=16;n*=2) begin
            run(n,2,0,0,1,0);
            run(n,2,0,0,0,0);
            run(n,2,0,0,0,1);
            for (int s=0;s<4;s+=3) begin
                run(n,0,1,s,0,0);
                run(n,1,1,s,1,0);
                run(n,3,1,s,0,0);
                run(n,2,(1<<n)-1,s,1,0);
                run(n,2,1<<(n-1),s,1,0);
                run(n,3,1,s,0,1);
                run(n,2,(1<<n)-1,s,0,1);
                run(n,1,1,s,1,0,1);
            end
        end
        if (failures) $fatal(1,"%0d of %0d Sync Header cases failed",failures,cases);
        $display("PASS %0d Gen5 x8/x16 Sync Header cases with complete and interrupted TLPs",cases);
        $finish;
    end
endmodule
