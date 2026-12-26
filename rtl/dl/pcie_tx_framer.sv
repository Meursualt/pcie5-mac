// Accept a complete packet on the first transfer. A replay uses its saved
// sequence number and LCRC. No link-side stall is possible inside a packet.
module pcie_tx_framer #(
    parameter int LANES=4, PIPE_WIDTH=32, MAX_PAYLOAD=128,
    localparam int TLP_W=8*(MAX_PAYLOAD+20)
) (
    input  logic clk, rst_n, link_up, legacy,
    input  logic [4:0] link_width,
    input  logic valid, is_dllp,
    input  logic [TLP_W-1:0] packet,
    input  logic [10:0] dwords,
    input  logic [11:0] seq,
    input  logic [31:0] lcrc,
    output logic ready, sent_tlp,
    input  logic step, pause_req,
    input  logic [3:0] block_offset,
    output logic paused,
    output logic [LANES*PIPE_WIDTH-1:0] data,
    output logic [LANES*PIPE_WIDTH/8-1:0] data_k
);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    localparam int B=PIPE_WIDTH/8, BYTES=LANES*B;
    localparam int FRAME=TLP_W+64;
    localparam int A=$clog2(FRAME/8+1);
    wire [6:0] beat_bytes=7'(link_width*B);
    wire [8:0] block_left=(9'd16-9'(block_offset))*link_width;
    logic [FRAME-1:0] frame, shifter;
    logic [A-1:0] remaining;
    logic sending_dllp, in_eds;
    wire busy=remaining!=0;
    wire start=link_up && !busy && valid && !pause_req;
    wire sending=link_up && (busy || start);
    wire [A-1:0] length=is_dllp ? 8 : A'((dwords+2)*4);
    wire [A-1:0] left=busy ? remaining : length;
    wire [FRAME-1:0] image=busy ? shifter : frame;
    wire last=left<=A'(beat_bytes);
    wire emit_eds=link_up && !legacy && pause_req && !busy &&
                  (in_eds || (block_left>=4 && block_left<=9'(beat_bytes)+9'd3));
    assign ready=link_up && step && !busy && !pause_req;
    assign sent_tlp=step && sending && last && !(busy ? sending_dllp : is_dllp);
    assign paused=link_up && step && pause_req &&
                  (legacy ? (!busy || last) : (emit_eds && block_left==9'(beat_bytes)));

    wire [15:0] check;
    pcie_crc #(.WIDTH(16),.SEED_ONES(1)) crc16(.data(packet[31:0]),.value(check));
    wire [47:0] dl={~check,packet[31:0]};
    always @* begin : pack
        frame=0;
        if (is_dllp) frame[63:0]=legacy ? {END_K,dl,SDP} : {dl,SDP_TOKEN};
        else if (legacy) begin
            frame[23:0]={seq[7:0],4'b0,seq[11:8],STP};
            frame[24+:TLP_W]=packet;
            frame[24+32*dwords+:40]={END_K,lcrc};
        end else begin
            frame[31:0]=stp_token(dwords+11'd2,seq);
            frame[32+:TLP_W]=packet;
            frame[32+32*dwords+:32]=lcrc;
        end
    end
    always @* begin
        data=0; data_k=0;
        for (int j=0;j<BYTES;j++) begin
            if (j<beat_bytes) begin
                if (sending && j<left) begin
                    data[8*j+:8]=image[8*j+:8];
                    data_k[j]=legacy && ((start && j==0) || A'(j+1)==left);
                end else if (legacy && sending && link_width>=8 &&
                             (j & ~(int'(link_width)-1))<left) begin
                    data[8*j+:8]=PAD;
                    data_k[j]=1;
                end else if (emit_eds && int'(block_left)-j<=4)
                    data[8*j+:8]=EDS_TOKEN[8*(4-int'(block_left)+j)+:8];
            end
        end
    end
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) begin remaining<=0; in_eds<=0; end
        else if (!link_up) begin remaining<=0; in_eds<=0; end
        else if (step) begin
            in_eds<=emit_eds && !paused;
            if (sending) remaining<=last ? 0 : left-A'(beat_bytes);
        end
    always_ff @(posedge clk)
        if (step && sending && !last) begin
            shifter<=image>>(beat_bytes*8);
            if (start) sending_dllp<=is_dllp;
        end
endmodule
