// Four reversed physical lanes. The elastic buffers have independently
// inserted or removed SKPs. PIPE data-valid gaps also differ by lane.
module tb_skew;
    import pcie_pkg::*;
    bit clk, rst_n;
    bit [2:0] gen;
    bit [3:0] step, start;
    bit [7:0] header;
    bit [127:0] raw;
    bit [15:0] keys;
    wire [127:0] scrambled, decoded;
    wire [15:0] decoded_k;
    wire [3:0] parity, parity_error, lane_error;
    wire [22:0] lfsr[4];
    wire valid, block_start, os_boundary, rx_error;
    int wc, markers, consecutive;
    wire [3:0] idles;
    always #5 clk=!clk;
    for (genvar i=0;i<4;i++) begin : lane
        pcie_lane_codec tx(.clear_parity(1'b0),.clk,.rst_n,.idle(1'b0),.step(step[i]),.gen,.seed_index(3'(3-i)),
            .disable_scramble(1'b0),.precode(gen==5),.start_block(start[i]),
            .header(header[2*i+:2]),.data_k(keys[4*i+:4]),.data_in(raw[32*i+:32]),
            .controls(header[2*i+:2]==HDR_DATA ? '0 : {keys[4*i+:4],raw[32*i+:32]}),
            .data_out(scrambled[32*i+:32]),.lfsr(lfsr[i]),.parity(parity[i]));
    end
    pcie_phy_rx rx(.clk,.rst_n,.gen,.state(pcie_pkg::L0),.disable_scramble(1'b0),
        .precode(gen==5),.check_pattern(1'b0),.seed_index({3'd0,3'd1,3'd2,3'd3}),
        .rx_valid(4'hf),.rx_data_valid(step),.rx_start_block(start),.rx_elec_idle(4'd0),
        .rx_header(header),.rx_status(12'd0),.rx_data(scrambled),.rx_k(keys),
        .active(4'hf),.link_width(5'd4),.lane_base(4'd0),.reversed(1'b1),.clear_runs(1'b0),
        .capture_data(rst_n),.framing_error(1'b0),.idles,.parity_error,.lane_error,.stream_valid(valid),.block_start,
        .os_boundary,.rx_error,.stream_data(decoded),.stream_k(decoded_k));

    bit [7:0] symbol[4][256];
    bit [1:0] flag[4][256];
    int length[4], pos[4];
    task automatic append_symbol(input int lane_no, input logic [7:0] value, input logic [1:0] kind=0);
        symbol[lane_no][length[lane_no]]=value;
        flag[lane_no][length[lane_no]]=kind;
        length[lane_no]++;
    endtask
    // In the first block one lane breaks each seven-Idle run.
    // Move the eighth common Idle across the four positions of a word.
    function automatic bit [7:0] stream_byte(input int n, t, lane_no);
        if (n==0) return 8'((t==7 && lane_no==0) || (t==15 && lane_no==3));
        if (n==1 && t>=int'(gen)%4 && t<int'(gen)%4+8) return 0;
        return 8'(64*n+4*t+lane_no);
    endfunction
    task automatic build_lane(input int i);
        length[i]=0; pos[i]=0;
        if (gen<3) repeat(2) begin
            append_symbol(i,COM,1); append_symbol(i,0); append_symbol(i,3-i);
            append_symbol(i,32); append_symbol(i,6); append_symbol(i,0);
            repeat(10) append_symbol(i,TS2_ID);
        end else begin
            append_symbol(i,SDS,HDR_OS); repeat(15) append_symbol(i,gen==5 ? 8'h87 : 8'h55);
        end
        for (int n=0;n<6;n++) begin
            for (int j=0;j<16;j++) append_symbol(i,stream_byte(n,j,3-i),gen>=3 && j==0 ? HDR_DATA : 0);
            if (n==5) break;
            if (gen<3) repeat(2) begin
                append_symbol(i,COM,1);
                repeat(1+(n+i)%5) append_symbol(i,SKP,1);
            end else begin
                append_symbol(i,skp_id(gen),HDR_OS);
                repeat(4*(1+(n+i)%5)-1) append_symbol(i,skp_id(gen));
                append_symbol(i,gen>=4 && n%2 ? SKP_CTL : SKP_END,3);
                repeat(3) append_symbol(i,0);
            end
        end
    endtask
    task automatic drive(input int cycle);
        step=0; start=0; header=0; keys=0; raw=0;
        for (int i=0;i<4;i++) if (cycle>=2*i && pos[i]<length[i] && (cycle+3*i)%17!=2) begin
            step[i]=1;
            for (int j=0;j<4;j++) begin
                raw[32*i+8*j+:8]=symbol[i][pos[i]+j];
                if (gen<3) keys[4*i+j]=flag[i][pos[i]+j]==1;
            end
            if (gen>=3) begin
                if (flag[i][pos[i]]==3) begin
                    if (symbol[i][pos[i]]==SKP_CTL)
                        raw[32*i+:32]={16'b0,{3{parity[i]}},5'b0,SKP_CTL};
                    else raw[32*i+:32]={lfsr[i][7:0],lfsr[i][15:8],parity[i],lfsr[i][22:16],SKP_END};
                end else begin
                    header[2*i+:2]=flag[i][pos[i]];
                    start[i]=flag[i][pos[i]]!=0;
                end
            end
            pos[i]+=4;
        end
    endtask
    always @(posedge clk) if (rst_n) begin
        if (idles!==4'(consecutive))
            $fatal(1,"Gen%0d Idle count %0d expected %0d after %0d words",gen,idles,consecutive,wc);
        if (rx_error || |lane_error || |parity_error) $fatal(1,"Gen%0d error at beat %0d",gen,wc);
        if (os_boundary) begin
            if (valid || wc!=4*(markers+1)) $fatal(1,"marker passed earlier data");
            markers++;
        end
        if (valid) begin
            for (int j=0;j<16;j++)
                if (decoded[8*j+:8]!==stream_byte(wc/4,4*(wc%4)+j/4,j%4) || decoded_k[j])
                    $fatal(1,"Gen%0d beat%0d byte%0d received %h",gen,wc,j,decoded[8*j+:8]);
            if (block_start!==(gen>=3 && wc%4==0)) $fatal(1,"block position");
            for (int j=0;j<4;j++) if (consecutive<8)
                consecutive=decoded[32*j+:32]==0 ? consecutive+1 : 0;
            wc++;
        end
    end
    initial begin
        for (int g=1;g<=5;g++) begin
            gen=g; rst_n=0; wc=0; markers=0; consecutive=0;
            for (int i=0;i<4;i++) build_lane(i);
            repeat(2) @(negedge clk); rst_n=1;
            for (int cycle=0;cycle<80;cycle++) begin drive(cycle); @(negedge clk); end
            if (consecutive!=8 || wc!=24 || markers!=(g>=3 ? 5 : 0)) $fatal(1,"Gen%0d got %0d beats %0d markers",g,wc,markers);
        end
        $display("PASS Gen1-5 x4 reversed deskew, common Idle across all byte offsets, independent elastic SKP lengths and PIPE clock gaps");
        $finish;
    end
endmodule
