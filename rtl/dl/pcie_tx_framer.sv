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
    input  logic [31:0] dllp,
    input  logic [10:0] dwords,
    input  logic [11:0] seq,
    input  logic [31:0] lcrc,
    output logic ready, sent_tlp, new_end, busy,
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
    // A new frame can follow the tail of the previous one. Both
    // encodings use multiples of four bytes. At x1/x2/x4 every new
    // frame starts on lane 0, at x8/x16 it may start on lane 4*N.
    assign busy=remaining!=0;
    wire available=remaining<A'(beat_bytes) && !pause_req && link_up;
    wire start=available && valid;
    wire sending=link_up && (busy || start);
    wire [A-1:0] length=is_dllp ? 8 : A'((dwords+2)*4);
    wire [A-1:0] left=remaining+(start ? length : 0);
    wire last=left<=A'(beat_bytes);
    wire [8*BYTES-1:0] head=frame[8*BYTES-1:0] << {remaining[6:0],3'b0};
    // A packet tail and the final EDS DW can share one PIPE transfer.
    wire emit_eds=link_up && !legacy && pause_req &&
                  (in_eds || (block_left>=4 && block_left<=9'(beat_bytes)+9'd3 &&
                              remaining<=A'(block_left-4)));
    assign ready=step && available;
    // A beat can contain an old tail and the head of a longer TLP.
    assign new_end=step && start && last && !is_dllp;
    assign sent_tlp=new_end || (step && link_up && busy && remaining<=A'(beat_bytes) && !sending_dllp);
    // Legacy can yield at every frame boundary, including a packet
    // started and finished on this beat. Block streams still need EDS.
    assign paused=link_up && step &&
                  (legacy ? last : (emit_eds && block_left==9'(beat_bytes)));

    // Prepare the DLLP and its CRC while the TLP grant is resolved.
    wire [15:0] check;
    pcie_crc #(.WIDTH(16),.SEED_ONES(1)) crc16(.data(dllp),.value(check));
    wire [47:0] dl={~check,dllp};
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
                if (link_up && j<left) begin
                    data[8*j+:8]=j<remaining ? shifter[8*j+:8] : head[8*j+:8];
                    data_k[j]=legacy && (A'(j)==remaining || A'(j+1)==remaining || A'(j+1)==left);
                end else if (legacy && link_up && link_width>=8 &&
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
    wire [6:0] consumed=beat_bytes-(start ? remaining[6:0] : 0);
    always_ff @(posedge clk)
        if (step && sending && !last) begin
            shifter<=(start ? frame : shifter)>>{consumed,3'b0};
            if (start) sending_dllp<=is_dllp;
        end
endmodule
