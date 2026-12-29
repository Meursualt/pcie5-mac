// Verify physical Lane Error Status for mixed block types around EDS.
module tb_split_lane;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    bit clk, rst_n, capture, reversed;
    bit [4:0] width;
    bit [3:0] base;
    bit [15:0] active, step, first;
    bit [31:0] headers;
    bit [511:0] raw;
    wire [511:0] data;
    wire [63:0] data_k;
    wire [15:0] local_error, framing_lane, mixed_data, phy_lane_error;
    wire expect_os;
    wire [15:0] lane_error=phy_lane_error | (expect_os ? mixed_data : '0);
    wire [31:0] status;
    for (genvar i=0;i<16;i++)
        assign phy_lane_error[i]=local_error[i] || (active[i] &&
            framing_lane[reversed ? base+width-1-i : i-base]);
    pcie_config #(.LANES(16)) cfg(.clk,.rst_n,.hot_reset(1'b0),.gen(3'd5),
        .write(1'b0),.addr(12'h128),.lane_error,.rdata(status));
    wire valid, marker, block_start, rx_error, framing_error, ended;
    always #5 clk=!clk;

    pcie_phy_rx #(.LANES(16)) rx(.clk,.rst_n,.state(pcie_pkg::L0),.gen(3'd5),
        .disable_scramble(1'b0),.precode(1'b0),.check_pattern(1'b0),.seed_index(48'd0),
        .rx_valid(active),.rx_data_valid(step),.rx_start_block(first),.rx_elec_idle(16'd0),
        .rx_header(headers),.rx_status(48'd0),.rx_data(raw),.rx_k(64'd0),.active,
        .link_width(width),.lane_base(base),.reversed,.clear_runs(1'b0),.capture_data(capture),
        .framing_error,.lane_error(local_error),.mixed_data,.stream_valid(valid),.block_start,
        .os_boundary(marker),.rx_error,.stream_data(data),.stream_k(data_k));
    pcie_rx_framer #(.LANES(16)) parse(.clk,.rst_n,.clear(!capture || rx_error),.legacy(1'b0),
        .link_width(width),.valid,.block_start,.os_boundary(marker),.data,.data_k,.framing_error,
        .stream_end(ended),.framing_lane,.expect_os);

    localparam logic [127:0] SDS5={{15{8'h87}},8'he1}, SKP5={32'h000000e1,{12{8'h99}}};
    localparam int AFTER_EDS=0, AFTER_DATA=1, AFTER_SDS=2, AFTER_SKP=3, OVERFLOW=4, FLUSH=5;
    int phy_errors, frame_errors, endings, reports, cases, failures;
    always @(posedge clk) if (rst_n) begin
        if (rx_error) phy_errors++;
        if (framing_error) frame_errors++;
        if (ended) endings++;
        if (|framing_lane || (expect_os && |mixed_data)) reports++;
        if (|mixed_data && (!rx_error || valid || marker)) $fatal(1,"bad mixed header timing");
        if (valid && |data_k) $fatal(1,"K flags leaked into a Data Block");
    end

    // Generate the first Data Block mask after the four SDS words.
    bit [31:0] mask[8];
    task automatic run(input int n, offset, delay_beats, input bit reverse,
                       input int phase, input bit [15:0] data_lanes, undefined_lanes=0, input int gap=0);
        int j, logical_lane, last, duration, expected_phy, expected_frame;
        bit [15:0] target;
        bit eds, stall;
        cases++; rst_n=0; capture=0; step=0; first=0;
        width=n; base=offset; reversed=reverse; active=((1<<n)-1)<<offset;
        repeat(2) @(negedge clk);
        rst_n=1; capture=1; phy_errors=0; frame_errors=0; endings=0; reports=0;
        eds=phase!=AFTER_DATA && phase!=AFTER_SDS;
        stall=phase==OVERFLOW || phase==FLUSH;
        last=phase==AFTER_SDS ? 4 : phase==AFTER_SKP ? 12 : 8;
        duration=phase==OVERFLOW ? 17 : phase==FLUSH ? 1 : 4;
        for (int t=0;t<last+duration+delay_beats;t++) begin
            step=0; first=0; headers=0; raw=0;
            if (t==last) repeat(gap) @(negedge clk);
            for (int i=0;i<16;i++) if (active[i]) begin
                j=t-(i==offset ? 0 : delay_beats);
                logical_lane=reverse ? n-1-(i-offset) : i-offset;
                if (j>=0 && j<last+duration && (!stall || j<last || i==offset)) begin
                    step[i]=1; first[i]=j%4==0;
                    if (j<4) begin
                        headers[2*i+:2]=HDR_OS;
                        raw[32*i+:32]=SDS5[32*j+:32];
                    end else if (j<8 && j<last) begin
                        headers[2*i+:2]=HDR_DATA;
                        raw[32*i+:32]=mask[j];
                        if (eds && j==7 && logical_lane>=n-4)
                            raw[32*i+24+:8]^=EDS_TOKEN[8*(logical_lane-n+4)+:8];
                    end else if (j<last || !(data_lanes[i] || undefined_lanes[i])) begin
                        headers[2*i+:2]=HDR_OS;
                        raw[32*i+:32]=SKP5[32*(j%4)+:32];
                    end else headers[2*i+:2]=undefined_lanes[i] ? 2'b11 : HDR_DATA;
                end
            end
            @(negedge clk);
        end
        step=0; first=0;
        if (phase==FLUSH) capture=0;
        repeat(5) @(negedge clk);
        target=undefined_lanes | (phase==AFTER_EDS ? data_lanes : 0);
        expected_phy=phase==OVERFLOW || (!stall && data_lanes!=0 && data_lanes!=active);
        expected_frame=(phase==AFTER_EDS && data_lanes==active) ||
                       (!eds && !data_lanes) || (phase==AFTER_SKP && !data_lanes);
        if (status!==32'(target) || phy_errors!=expected_phy || frame_errors!=expected_frame ||
            endings!=eds || reports!=(phase==AFTER_EDS && data_lanes!=0)) begin
            failures++;
            $display("x%0d base%0d reverse%0d skew%0d phase%0d data=%h bad=%h expected=%h got=%h PHY=%0d frame=%0d EDS=%0d reports=%0d",
                n,offset,reverse,delay_beats,phase,data_lanes,undefined_lanes,target,status,
                phy_errors,frame_errors,endings,reports);
        end
    endtask

    initial begin
        bit [22:0] q;
        q=23'hffff;
        for (int j=0;j<8;j++) for (int b=0;b<32;b++) begin
            mask[j][b]=q[22];
            q=(q<<1) ^ (q[22] ? 23'h210125 : 0);
        end
        for (int rev=0;rev<2;rev++) begin
            run(8,0,0,rev,AFTER_EDS,16'h0024);
            run(8,8,0,rev,AFTER_EDS,16'h4100,0,6);
            run(8,8,2,rev,AFTER_EDS,16'h8200);
            run(16,0,3,rev,AFTER_EDS,16'h1301);
            run(4,4,1,rev,AFTER_EDS,16'h0020,16'h0080);
            run(8,0,2,rev,AFTER_EDS,16'h0080,16'h007f);
            run(8,8,1,rev,AFTER_EDS,16'hff00);
            run(8,0,2,rev,AFTER_DATA,16'h0024);
            run(8,0,0,rev,AFTER_SDS,0);
            run(8,0,2,rev,AFTER_SKP,0);
            run(8,0,1,rev,AFTER_SKP,16'h0024);
            run(8,0,0,rev,OVERFLOW,16'h0001);
            run(8,0,0,rev,FLUSH,16'h0001);
        end
        if (failures) $fatal(1,"%0d of %0d Lane Error Status cases failed",failures,cases);
        $display("PASS %0d block transition and Lane Error Status cases",cases);
        $finish;
    end
endmodule
