// PIPE is lane-major, the data link is symbol-time-major. A lane
// group can begin at any physical lane. Only the group shift needs
// a variable distance. Width and reversal select fixed permutations.
module pcie_lane_map #(
    parameter int LANES=4, PIPE_WIDTH=32,
    parameter bit RX=0
) (
    input logic [4:0] link_width,
    input logic [3:0] lane_base,
    input logic reversed,
    input logic [LANES*PIPE_WIDTH-1:0] data_in,
    input logic [LANES*PIPE_WIDTH/8-1:0] k_in,
    output logic [LANES*PIPE_WIDTH-1:0] data_out,
    output logic [LANES*PIPE_WIDTH/8-1:0] k_out
);
    localparam int B=PIPE_WIDTH/8;
    wire [9*LANES*B-1:0] symbols, src, dst;
    logic [9*LANES*B-1:0] mapped;
    for (genvar i=0;i<LANES*B;i++) begin
        assign symbols[9*i+:9]={k_in[i],data_in[8*i+:8]};
        assign {k_out[i],data_out[8*i+:8]}=dst[9*i+:9];
    end
    // Select two distance bits together for a 4:1 mux per stage.
    localparam int S=$clog2(LANES);
    wire [9*LANES*B-1:0] sh[0:(S+1)/2];
    assign sh[0]=RX ? symbols : mapped;
    for (genvar s=0;s<S;s+=2) begin
        localparam int OFFSET=(9*B)<<s;
        wire [9*LANES*B-1:0] v=sh[s/2];
        if (s+1==S) begin
            assign sh[s/2+1]=!lane_base[s] ? v : RX ? v>>OFFSET : v<<OFFSET;
        end else begin
            logic [9*LANES*B-1:0] shifted;
            always_comb case (lane_base[s+:2])
                1: shifted=RX ? v>>OFFSET : v<<OFFSET;
                2: shifted=RX ? v>>(2*OFFSET) : v<<(2*OFFSET);
                3: shifted=RX ? v>>(3*OFFSET) : v<<(3*OFFSET);
                default: shifted=v;
            endcase
            assign sh[s/2+1]=shifted;
        end
    end
    assign src=RX ? sh[(S+1)/2] : symbols;
    assign dst=RX ? mapped : sh[(S+1)/2];
    // The negotiated widths select mutually exclusive permutations.
    function automatic logic [9*LANES*B-1:0] permute(input int w);
        int a, mirror, d;
        permute='0;
        if (w<=LANES)
            for (int i=0;i<w;i++) for (int j=0;j<B;j++) begin
                a=RX ? i*B+j : j*w+i;
                mirror=RX ? (w-1-i)*B+j : j*w+w-1-i;
                d=RX ? j*w+i : i*B+j;
                permute[9*d+:9]=reversed ? src[9*mirror+:9] : src[9*a+:9];
            end
    endfunction
    always_comb case (link_width)
        1: mapped=permute(1);
        2: mapped=permute(2);
        4: mapped=permute(4);
        8: mapped=permute(8);
        16: mapped=permute(16);
        default: mapped='0;
    endcase
endmodule
