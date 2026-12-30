// Single-function completer. Keep the posted path independent of a pending
// read, and split memory responses only on natural 128-byte RCB boundaries.
module pcie_completer #(
    parameter bit ROOT_PORT=0,
    parameter int MAX_PAYLOAD=128, BAR0_BYTES=4096,
    localparam int W=MAX_PAYLOAD*8, TLP_W=W+160
) (
    input  logic clk, rst_n, dl_up, np_oversize,
    input  logic [15:0] bdf,
    input  logic memory_enable, rx_np_upstream,
    input  logic [63:0] bar0,
    input  logic [2:0] mps, next_mps,
    input  logic [pcie_tlp_pkg::POST_CFG_W-1:0] rx_posted_cfg,
    input  logic [1:0] rx_valid,
    output logic [1:0] rx_ready,
    input  logic [2*TLP_W-1:0] rx_tlp,
    input  logic [21:0] rx_len,
    output logic cpl_valid,
    input  logic cpl_ready,
    output logic [TLP_W-1:0] cpl,
    output logic [10:0] cpl_len,
    output logic cfg_write,
    output logic [11:0] cfg_addr,
    output logic [3:0] cfg_be,
    output logic [31:0] cfg_wdata,
    output logic [15:0] cfg_target,
    input  logic [31:0] cfg_rdata,
    // Posted writes must pass a stalled Non-Posted target (Base 5.0 Table 2-40).
    output logic mem_p_valid,
    input  logic mem_p_ready,
    output logic [63:0] mem_p_addr,
    output logic [10:0] mem_p_len,
    output logic [3:0] mem_p_first_be, mem_p_last_be,
    output logic [W-1:0] mem_p_data,
    output logic mem_np_valid, mem_np_write, mem_np_io,
    input  logic mem_np_ready,
    output logic [63:0] mem_np_addr,
    output logic [10:0] mem_np_len,
    output logic [3:0] mem_np_first_be, mem_np_last_be,
    output logic [31:0] mem_np_wdata,
    input  logic mem_rsp_valid, mem_abort,
    output logic mem_rsp_ready,
    input  logic [W-1:0] mem_rdata,
    output logic message_valid,
    output logic [159:0] message,
    output logic [1:0] unsupported, poison,
    output logic malformed, aborted, completer_busy
);
    import pcie_tlp_pkg::*;
    localparam logic [63:0] BAR_MASK=~(64'(BAR0_BYTES)-1'b1);
    // Only an RP can change MPS locally while a read occupies the NP port.
    localparam bit RESIZE=ROOT_PORT && MAX_PAYLOAD>128;
    localparam logic [2:0] IDLE=0, ISSUE=1, WAIT_DATA=2, RETURN=3, REALIGN=4, DRAIN=5;
    logic [2:0] state;
    logic [63:0] address;
    logic [10:0] left, completed, offered;
    logic [2:0] saved_mps;
    logic [12:0] remaining;
    logic [6:0] lower;
    logic [3:0] first_be, last_be;
    logic [63:0] original;
    logic [31:0] io_data;
    logic io, io_write;
    wire [TLP_W-1:0] p=rx_tlp[0+:TLP_W], np=rx_tlp[TLP_W+:TLP_W];
    wire [10:0] plen=length_dw(p[31:0]), nlen=length_dw(np[31:0]);
    wire [63:0] pa=address_of(p[127:0]), na=address_of(np[127:0]);
    wire [12:0] p_end={1'b0,pa[11:0]}+{plen,2'b0};
    // An unsupported Translation Request still needs a UR. Bits 11:2
    // do not address data within a page (Base 5.0 section 10.2.2.4).
    wire [11:0] offset=np[4:0]==0 && np[19:18]==1 ? 12'd0 : na[11:0];
    wire [12:0] np_end={1'b0,offset}+{nlen,2'b0};
    posted_cfg_t saved;
    assign saved=rx_posted_cfg;
    wire [1:0] mem_hit;
    for (genvar i=0;i<2;i++) begin : decode
        wire [63:0] a=i==0 ? pa : na;
        if (ROOT_PORT) begin
            // A request back to the same downstream window is unsupported.
            if (i==0)
                assign mem_hit[i]=saved.master && !(saved.memory_enable &&
                    mem_downstream(a,saved.mem_window,saved.pref_window,saved.pref_upper_base,saved.pref_upper_limit));
            else assign mem_hit[i]=rx_np_upstream;
        end else begin
            // For sub-page BARs also check the exclusive end of the request.
            wire [12:0] page_end=i==0 ? p_end : np_end;
            wire [63:0] base=i==0 ? {saved.mem_window,saved.pref_window} : bar0;
            wire enabled=i==0 ? saved.memory_enable : memory_enable;
            assign mem_hit[i]=enabled && (a & BAR_MASK)==base &&
                (BAR0_BYTES>=4096 || page_end<=13'(BAR0_BYTES)+13'(base[11:0]));
        end
    end
    wire cfg=np[7:0]==8'h04 || np[7:0]==8'h44;
    wire ioreq=np[7:0]==8'h02 || np[7:0]==8'h42;
    wire load=np[7:0]==8'h00 || np[7:0]==8'h20;
    wire read_request=load || np[4:0]==1;
    wire atomic=np[4:2]==3'b011;
    wire cas=np[4:0]==5'h0e;
    wire [12:0] operand=cas ? {1'b0,nlen,1'b0} : {nlen,2'b0};
    wire bad_operand=(operand!=4 && operand!=8 && !(cas && operand==16)) ||
                     (na[3:0] & (operand[3:0]-1'b1))!=0;
    wire store=p[7:0]==8'h40 || p[7:0]==8'h60;
    wire msg=p[7:3]==5'b00110 || p[7:3]==5'b01110;
    wire [3:0] nf=read_request && np[8] ? 4'hf : np[59:56];
    wire [3:0] nl=read_request && np[8] ? (nlen==1 ? 4'h0 : 4'hf) : np[63:60];
    wire [12:0] requested_bytes=read_request ? byte_count(nlen,nf,nl) : atomic ? operand : 13'd4;
    wire [6:0] first_address=read_request ? {offset[6:2],first_offset(nf)} : 0;
    wire [3:0] pf=p[59:56], pl=p[63:60];
    wire bad_p=malformed_packet(p[31:0],rx_len[10:0],saved.mps) ||
        (store && (!legal_be(plen,pa[2],pf,pl) || p_end>4096));
    wire bad_np=(MAX_PAYLOAD==128 ? malformed_packet(np[31:0],rx_len[21:11],mps) :
                 packet_dw(np[31:0])!=rx_len[21:11] || np_oversize) ||
        ((cfg || np[4:0]==5 || ioreq) && (nlen!=1 || nl!=0 || np[14:12]!=0 || np[21:20]!=0)) ||
        (atomic && bad_operand) ||
        (read_request && (!legal_be(nlen,offset[2],nf,nl) || np_end>4096));
    wire hit_p=store && p[19:18]==0 && mem_hit[0];
    wire hit_np=load && np[19:18]==0 && mem_hit[1];
    wire config_hit=cfg && !ROOT_PORT && cfg_target[2:0]==0;
    wire support_np=hit_np || config_hit || (ROOT_PORT && ioreq && rx_np_upstream);
    wire bad_data=p[6] && p[22];
    wire bad_np_data=np[6] && np[22];
    wire post_request=rx_valid[0] && hit_p && !bad_p && !bad_data && pf!=0;
    wire take_np=rx_valid[1] && rx_ready[1];
    wire take_p=rx_valid[0] && rx_ready[0];
    assign rx_ready[0]=(dl_up || ROOT_PORT) && (!post_request || mem_p_ready);
    assign rx_ready[1]=dl_up && state==IDLE;
    assign message_valid=take_p && msg && !bad_p;
    assign message=p[159:0];
    assign unsupported={take_np && !bad_np && !support_np,take_p && !bad_p && !hit_p && !msg};
    assign malformed=(take_p && bad_p) || (take_np && bad_np);
    assign poison={take_np && bad_np_data && !bad_np,take_p && bad_data && !bad_p};
    assign aborted=dl_up && state==WAIT_DATA && mem_rsp_valid && mem_abort;

    assign cfg_target=swap16(np[79:64]);
    assign cfg_addr={np[83:80],np[95:90],2'b0};
    assign cfg_be=nf;
    assign cfg_wdata=np[127:96];
    assign cfg_write=take_np && config_hit && np[6] && !bad_np && !bad_np_data;

    // Base 5.0 section 2.3.1.1. Each non-final fragment ends on a
    // 128-byte boundary. Aligned reads can fill the entire configured MPS.
    wire [2:0] limit_mps=state==ISSUE ? mps : next_mps;
    wire [10:0] capacity=11'd32<<(RESIZE ? limit_mps : saved_mps);
    wire [10:0] boundary=capacity-11'(address[6:2]);
    wire [10:0] span=left<boundary ? left : boundary;
    // Keep each application command stable. If MPS falls afterwards,
    // one response can supply several Completions from the same buffer.
    wire [10:0] portion=RESIZE && offered!=0 ? offered : span;
    wire repack=RESIZE && state==REALIGN;
    wire failed=!repack && mem_abort;
    wire [10:0] payload=failed || io_write ? 0 : RESIZE && span<portion ? span : portion;
    wire [3:0] end_be=portion==left ? last_be : 4'hf;
    wire [12:0] consumed={completed,2'b0}-13'(lower[1:0]);
    assign mem_p_valid=(dl_up || ROOT_PORT) && post_request;
    assign mem_p_addr=pa;
    assign mem_p_len=plen;
    assign mem_p_first_be=pf;
    assign mem_p_last_be=pl;
    assign mem_p_data=p[5] ? p[128+:W] : p[96+:W];
    assign mem_np_valid=dl_up && state==ISSUE;
    assign mem_np_write=io_write;
    assign mem_np_io=io;
    assign mem_np_addr=address;
    assign mem_np_len=portion;
    assign mem_np_first_be=portion==1 && first_be==15 && end_be!=0 ? end_be : first_be;
    assign mem_np_last_be=portion==1 ? 4'h0 : end_be;
    assign mem_np_wdata=io_data;
    // The RP application owes one untagged response after its command
    // handshake, even if the link goes down before the data returns.
    wire drain=ROOT_PORT && state==DRAIN;
    assign mem_rsp_ready=(dl_up || ROOT_PORT) && (state==WAIT_DATA || drain);
    assign cpl_valid=dl_up && state==RETURN;
    // An old application response has no pending PCIe Completion.
    assign completer_busy=state!=IDLE && !drain;

    always_ff @(posedge clk) begin
        if (!rst_n) state<=IDLE;
        else if (!dl_up || drain)
            state<=ROOT_PORT && mem_rsp_ready && !mem_rsp_valid ? DRAIN : IDLE;
        else case (state)
            IDLE: if (take_np && !bad_np) begin
                original<=np[63:0];
                address<=na; left<=nlen; first_be<=nf; last_be<=nl;
                saved_mps<=mps; offered<=0;
                remaining<=requested_bytes;
                lower<=first_address;
                io<=ioreq; io_write<=ioreq && np[6]; io_data<=np[127:96];
                completed<=0;
                if (!support_np || bad_np_data) begin
                    cpl<=TLP_W'(completion_header(np[63:0],bdf,UR,0,requested_bytes,first_address));
                    cpl_len<=3;
                    state<=RETURN;
                end else if (config_hit || nf==0) begin
                    // A zero-byte Memory or I/O request has no side effects.
                    cpl<=TLP_W'({config_hit && !np[6] ? cfg_rdata : 32'b0,
                        completion_header(np[63:0],cfg_write ? cfg_target : bdf,SC,np[6] ? 0 : 1,
                            requested_bytes,first_address)});
                    cpl_len<=np[6] ? 3 : 4;
                    state<=RETURN;
                end else state<=ISSUE;
            end
            ISSUE: begin
                offered<=portion;
                if (mem_np_ready) state<=WAIT_DATA;
            end
            WAIT_DATA, REALIGN: begin
                if (repack && completed!=0) begin
                    // Only the resize path shifts. Use fixed 128 B and DW
                    // steps instead of a full-payload variable barrel shifter.
                    cpl[TLP_W-1:96]<=completed>=32 ? cpl[TLP_W-1:96]>>1024 : cpl[TLP_W-1:96]>>32;
                    completed<=completed-(completed>=32 ? 32 : 1);
                end else if (repack || mem_rsp_valid) begin
                    completed<=payload;
                    cpl_len<=3+payload;
                    if (!repack) cpl[TLP_W-1:96]<={64'd0,mem_rdata};
                    cpl[95:0]<=completion_header(original,bdf,failed ? CA : SC,payload,remaining,lower);
                    state<=RETURN;
                end
            end
            RETURN: if (cpl_ready) begin
                if (completed!=0 && completed<left) begin
                    address<=address+64'(completed)*4;
                    left<=left-completed;
                    remaining<=remaining-consumed;
                    lower<=0;
                    first_be<=4'hf;
                    offered<=offered-completed;
                    state<=RESIZE && completed<offered ? REALIGN : ISSUE;
                end else state<=IDLE;
            end
            default: state<=IDLE;
        endcase
    end
endmodule
