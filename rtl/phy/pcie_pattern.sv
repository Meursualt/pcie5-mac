// Polling.Compliance and Loopback noise on one lane, Base 5.0 4.2.8-12.
// High-rate data blocks are scrambled by the normal lane codec.
module pcie_pattern #(
    parameter int PIPE_WIDTH=32
) (
    input  logic clk, rst_n, enable, step, modified, jitter, sos,
    input  logic [2:0] gen, lane,
    input  logic [3:0] preset,
    input  logic [7:0] error_status,
    output logic [PIPE_WIDTH-1:0] data,
    output logic [PIPE_WIDTH/8-1:0] data_k,
    output logic [1:0] header,
    output logic negative, boundary
);
    import pcie_pkg::*;
    localparam int B=PIPE_WIDTH/8;
    wire legacy=gen<3;
    logic [3:0] pos;
    logic [2:0] delay_lane;
    logic [10:0] symbols;
    logic [8:0] block_no;
    logic [7:0] group;
    logic second, skips;
    logic [7:0] saved_error;
    wire [7:0] err=pos==0 ? error_status : saved_error;
    wire delay_this=delay_lane==lane;
    wire [3:0] last_pos=legacy && (!modified || skips) ? 4'(8-B) : 4'(16-B);
    wire last=pos==last_pos;
    assign boundary=step && last;
    assign negative=step && enable && legacy && !skips && pos==0;

    always_ff @(posedge clk) begin
        if (!rst_n || !enable) begin
            pos<=0; block_no<=0; group<=0; second<=0; delay_lane<=0; skips<=0; symbols<=0;
        end else if (step) begin
            if (pos==0) saved_error<=error_status;
            pos<=last ? 0 : pos+4'(B);
            if (legacy) begin
                if (last && !skips) delay_lane<=delay_lane+1'b1;
                if (last && sos && !skips && symbols>=11'(1280-B)) begin
                    symbols<=0; skips<=1;
                end else begin
                    symbols<=symbols+11'(B);
                    if (last) skips<=0;
                end
            end else if (last) begin
                if (!modified) block_no<=block_no==(gen==5 ? 36 : 35) ? 0 : block_no+1'b1;
                else if (gen==5 && group==0 && block_no==0 && !second) second<=1;
                else begin
                    second<=0;
                    if (block_no==256) begin group<=group+1'b1; block_no<=0; end
                    else block_no<=block_no+1'b1;
                end
            end
        end
    end

    // The two lane-specific measurement blocks identify the lane and
    // the chosen preset. The first wire symbol occupies bits 7:0.
    function automatic logic [127:0] marker(input logic third, input logic [2:0] n,
                                          input logic [3:0] p);
        logic [55:0] first, tail;
        logic [7:0] id;
        id=n==0 ? 0 : 8'(8'h0f*(n+1));
        first=56'h000000f0ffffff;
        tail=56'hffffff0f000000;
        if (third) begin
            if (n[1:0]==2) first={7{8'h55}};
            if (n==0) tail=56'hffffffff000000;
            if (n[1:0]==3) tail={7{8'h55}};
        end else case (n)
            0: begin first={7{8'h55}}; tail=0; end
            1: begin first=56'h0000000000ffff; tail={7{8'h55}}; end
            2: first=56'h00c0ffffffffff;
            3: first=56'h0000c0ffffffff;
            4: begin first={7{8'h55}}; tail=56'hff7f0000000000; end
            5: begin first=56'h00e0ffffffffff; tail={7{8'h55}}; end
            6: tail=56'hffffff07000000;
            7: tail=56'h000000000000f0;
        endcase
        return {tail,id,p,~p,first};
    endfunction

    wire [31:0] basic={8'h4a,COM,8'hb5,COM};
    wire [63:0] extended={COM,COM,err,err,basic};
    logic [127:0] pattern;
    logic [15:0] keys;
    always @* begin
        pattern=0; keys=0; header=0;
        if (legacy) begin
            if (skips) begin
                pattern[63:0]={2{{3{SKP}},COM}}; keys[7:0]='1;
            end else if (modified) begin
                pattern=delay_this ? {{4{EIE}},extended,{4{COM}}} : {2{extended}};
                keys=delay_this ? 16'hfc5f : 16'hc5c5;
            end else begin
                pattern[63:0]=delay_this ? {COM,COM,basic,COM,COM} : {2{basic}};
                keys[7:0]=delay_this ? 8'hd7 : 8'h55;
            end
        end else begin
            header=HDR_OS;
            if (jitter) pattern={16{8'h55}};
            else if (modified) begin
                if (block_no!=0) header=HDR_DATA;
                else if (group==0) pattern=exit_pattern(gen);
                else pattern={~err,err,8'haa,SKP_END,{12{skp_id(gen)}}};
            end else case (block_no)
                0: pattern={64'b0,{64{1'b1}}};
                1,2: pattern=marker(block_no==2,lane,preset);
                3: pattern=exit_pattern(gen);
                4: if (gen==5) pattern=exit_pattern(gen); else header=HDR_DATA;
                default: header=HDR_DATA;
            endcase
            if (pos!=0) header=0;
        end
        data=pattern[8*pos+:PIPE_WIDTH];
        data_k=keys[pos+:B];
    end
endmodule

// Status returned in both legacy error symbols or in a high-rate SKP.
module pcie_pattern_check #(
    parameter int PIPE_WIDTH=32
) (
    input  logic clk, rst_n, enable, legacy, step, aligned, receive_error,
    input  logic [PIPE_WIDTH-1:0] raw, decoded,
    input  logic [PIPE_WIDTH/8-1:0] data_k, keep,
    output logic [7:0] status
);
    import pcie_pkg::*;
    localparam int B=PIPE_WIDTH/8;
    logic [26:0] window;
    logic [35:0] shifted;
    logic found;
    logic [7:0] errors;
    always @* begin
        shifted={9'b0,window};
        found=!legacy && aligned;
        errors={1'b0,status[6:0]}+8'(legacy && receive_error);
        for (int j=0;j<B;j++) begin
            if (legacy) begin
                shifted={shifted[26:0],data_k[j],raw[8*j+:8]};
                if (shifted=={1'b1,COM,1'b0,8'hb5,1'b1,COM,1'b0,8'h4a} ||
                    shifted=={1'b1,COM,1'b0,8'h4a,1'b1,COM,1'b0,8'hb5}) found=1;
            end else if (keep[j] && decoded[8*j+:8]!=0) errors=errors+1'b1;
        end
    end
    always_ff @(posedge clk) begin
        if (!rst_n || !enable) begin window<=0; status<=0; end
        else if (step) begin
            window<=shifted[26:0];
            if (found) status[7]<=1;
            if (status[7] || (!legacy && found)) status[6:0]<=errors[7] ? 7'h7f : errors[6:0];
        end else if (!aligned) window<=0; // A PIPE pause alone preserves the prefix.
    end
endmodule
