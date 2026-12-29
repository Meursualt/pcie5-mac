// PIPE 5.1 sections 6.1.4 and 7. One independent message bus per lane.
// Figure of Merit feedback and optional per-rate PHY preset discovery.
module pcie_pipe_bus #(
    parameter logic [7:0] MIN_FOM=1,
    parameter bit DYNAMIC_PRESETS=0
) (
    input  logic clk, rst_n, phy_status,
    input  logic [7:0] p2m,
    output logic [7:0] m2p,
    input  logic polarity, align_blocks, eval_req, eval_reject, eval_phase, tx_eq_phase,
    input  logic [17:0] deemph,
    input  logic [2:0] gen,
    input  logic [4:0] pclk_rate,
    input  logic rate_ready,
    output logic presets_ready,
    output logic [197:0] preset_taps,
    output logic [11:0] local_limits,
    input  logic [11:0] peer_limits,
    input  logic [2:0] tx_margin,
    input  logic [11:0] margin_control,
    output logic [1:0] margin_status,
    output logic [6:0] samples,
    output logic [5:0] errors,
    output logic eval_done, eval_good, clear_done, margin_idle,
    input  logic elastic_reset
);
    localparam logic [3:0] WRITE=1, COMMIT=2, READ=3, RESPONSE=4, ACK=5;
    // The shadow image keeps every assigned status byte, including a
    // transaction group that writes the same byte more than once.
    function automatic logic [4:0] reg_index(input logic [11:0] addr);
        if (addr<14) return addr[4:0];
        // Sections 7.2.18-21 repeat the Gen3/4 FS and LF fields
        // from 7.2.7-10. Both address pairs access the same limits.
        if (addr>=12'h400 && addr<=12'h406)
            return (addr[2:0]<3 ? 5'd14 : 5'd3)+5'(addr[2:0]);
        return 5; // Reserved RX byte, always reads zero.
    endfunction
    typedef enum logic [1:0] {CMD,ADDRESS,VALUE} rx_state_t;
    typedef enum logic [2:0] {IDLE,WRITE_CMD,WRITE_ADDR,WRITE_DATA,READ_DATA} tx_state_t;
    rx_state_t rx_state;
    tx_state_t tx_state;
    logic [3:0] opcode, page;
    logic [4:0] idx;
    logic [135:0] shadow, live;
    logic [16:0] dirty;
    logic ack_pending, read_pending, waiting, bus_ready;
    localparam logic [2:0] NONE=0, FOM=1, MARGIN=2, CLEAR=3, PRESET=4, CLEAR_ACK=5;
    logic [2:0] posted;
    logic [2:0] prev_eval;
    logic clear_eval, clear_phase, invalid;
    // PIPE 5.1 section 7.1.7. Serialize RxEqEval low, InvalidRequest
    // high, then the simultaneous deassertion and next evaluation.
    wire in_phase=eval_phase && !clear_phase;
    wire evaluating=in_phase && eval_req && !clear_eval && !eval_reject && (!invalid || prev_eval[2]);
    logic [7:0] read_byte;
    wire [4:0] incoming=reg_index({page,p2m});
    wire [16:0] written=dirty | (17'd1<<idx);
    wire commit_in=rx_state==VALUE && opcode==COMMIT;
    wire ack_in=rx_state==CMD && p2m[7:4]==ACK;
    wire read_in=rx_state==ADDRESS && opcode==READ;
    wire ack_out=tx_state==IDLE && ack_pending;
    wire read_out=tx_state==IDLE && !ack_pending && read_pending;
    logic [135:0] updated;
    always @* begin
        updated=shadow;
        if (!dirty[0]) updated[1:0]=0;
        if (!dirty[3]) updated[24]=0;
        if (idx!=5) updated[8*idx+:8]=p2m;
    end
    assign samples=live[14:8];
    assign errors=live[21:16];
    assign eval_good=live[87:80]>=MIN_FOM;
    wire cleared=posted==CLEAR && commit_in && written[2] && updated[21:16]==0;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_state<=CMD; shadow<=0; live<=0; dirty<=0; opcode<=0; page<=0; idx<=0;
            ack_pending<=0; read_pending<=0; read_byte<=0;
            eval_done<=0; margin_status<=0; clear_done<=0; bus_ready<=0;
        end else if (bus_ready || !phy_status) begin
            // The first legal beat after PhyStatus drops can be a command.
            bus_ready<=1;
            ack_pending<=commit_in || (ack_pending && !ack_out);
            read_pending<=read_in || (read_pending && !read_out);
            eval_done<=0; margin_status<=0; clear_done<=cleared;
            live[1:0]<=0; live[24]<=0;
            case (rx_state)
                CMD: if (p2m[7:4]==WRITE || p2m[7:4]==COMMIT || p2m[7:4]==READ) begin
                    opcode<=p2m[7:4]; page<=p2m[3:0]; rx_state<=ADDRESS;
                end
                ADDRESS: begin
                    idx<=incoming;
                    if (opcode==READ) begin
                        read_byte<=live[8*incoming+:8];
                        rx_state<=CMD;
                    end else rx_state<=VALUE;
                end
                VALUE: begin
                    shadow<=updated;
                    dirty<=commit_in ? 0 : written;
                    rx_state<=CMD;
                    if (commit_in) begin
                        live<=updated;
                        eval_done<=written[10] && evaluating && prev_eval[0] && posted==FOM;
                        if (written[0]) margin_status<=updated[1:0];
                    end
                end
                default: rx_state<=CMD;
            endcase
        end
    end

    // Only the last write in a group is committed. Hold the complete group
    // stable on the wire even if the next request changes during the burst.
    logic [17:0] prev_deemph;
    logic [11:0] prev_limits;
    logic [9:0] prev_margin;
    logic [1:0] count_reset;
    wire [9:0] margin_levels={margin_control[11:4],margin_control[1:0]};
    // Only a step pulses its counter resets. A standalone Clear remains
    // requested until its zero report, unless the measurement is aborted.
    wire [1:0] resets=margin_control[3:2]==1 ? {1'b0,!clear_done} :
                      margin_control[0] ? count_reset | margin_control[3:2] : 0;
    assign margin_idle=!prev_margin[0] && posted!=MARGIN && posted!=CLEAR_ACK && posted!=CLEAR;
    wire [7:0] start_control={4'b0,resets,margin_control[1:0]};
    logic [2:0] prev_tx_margin;
    logic prev_align, prev_polarity, reset_pending;
    // Start RxEqInProgress with the first dispatched RxEqEval, even
    // if an earlier candidate expired while waiting for a write Ack.
    wire [2:0] eq_control={invalid && !prev_eval[0] && !evaluating,
                           in_phase && (prev_eval[1] || evaluating),evaluating};
    logic [11:0] addr, dest;
    logic [1:0] left, length;
    logic [23:0] payload, data;
    logic [7:0] saved_read;
    // PIPE 5.1 §§7.1.15 and 8.28. One committed 405h request yields
    // one atomic 400h..402h coefficient triplet. Read all eleven presets
    // during electrical idle, so changing a preset in EQ needs no query.
    wire [5:0] preset_index;
    wire query, block_taps;
    wire preset_reply=commit_in && posted==PRESET && &written[16:14];
    if (DYNAMIC_PRESETS) begin : preset_bank
        logic [2:0] loaded_gen, requested_gen;
        logic [3:0] slot;
        logic loaded;
        wire high=gen>=3;
        wire current=gen==loaded_gen;
        assign local_limits=gen==3 ? {live[61:56],live[53:48]} :
                            gen==4 ? {live[77:72],live[69:64]} : {live[109:104],live[101:96]};
        assign preset_index=(gen==3 ? 6'd0 : gen==4 ? 6'd11 : 6'd22)+6'(slot);
        assign query=high && current && slot<11;
        assign block_taps=high && (!current || !loaded);
        always_ff @(posedge clk or negedge rst_n)
            if (!rst_n) begin
                loaded_gen<=0; requested_gen<=0; slot<=0; loaded<=0;
            end else begin
                if (tx_state==WRITE_CMD && addr==12'h405) requested_gen<=loaded_gen;
                if (!current) begin
                    loaded_gen<=gen; slot<=0; loaded<=0;
                end else if (high && !loaded) begin
                    if (preset_reply && requested_gen==gen) slot<=slot+1'b1;
                    // Allow the equalizer to register the last entry.
                    loaded<=slot==11 && local_limits[5:0]!=0;
                end
            end
        always_ff @(posedge clk)
            if (preset_reply && current && requested_gen==gen)
                preset_taps[18*slot+:18]<={updated[133:128],updated[125:120],updated[117:112]};
    end else begin : static_profile
        assign local_limits=0;
        assign preset_taps=0;
        assign query=0;
        assign preset_index=0;
        assign block_taps=0;
    end

    // PIPE 5.1 §§8.28, 9.9. While answering EQ requests, time the
    // settings from the 404h commit. Write_ACK still gates new writes.
    // Rate changes retain the full settling interval after Write_ACK.
    wire writing_taps=addr>=12'h402 && addr<=12'h404 &&
                      ((waiting && !tx_eq_phase) || (tx_state!=IDLE && tx_state!=READ_DATA));
    wire taps_pending=block_taps || prev_deemph!=deemph || writing_taps;
    logic [10:0] settle;
    logic stable;
    // Include PCLK tolerance in 128 ns (Gen2) and 256 ns (Gen3+).
    wire [10:0] hold_cycles=(gen==2 ? 11'd9 : 11'd17)<<pclk_rate;
    assign presets_ready=!taps_pending && (gen==1 || stable);
    always_ff @(posedge clk) begin
        if (!rst_n || taps_pending) begin settle<=0; stable<=0; end
        else if (!stable) begin
            if (!rate_ready) settle<=0;
            else if (settle>=hold_cycles-1'b1) stable<=1;
            else settle<=settle+1'b1;
        end
    end

    always @* begin
        dest=0; data=0; length=1;
        if (prev_align!=align_blocks || reset_pending) begin
            // Merge a new pulse with a simultaneous alignment write.
            dest=12'h008; data[1:0]={reset_pending || elastic_reset,align_blocks};
        end else if (prev_polarity!=polarity) begin
            dest=12'h003; data[1]=polarity;
        end else if (query && posted==NONE) begin
            dest=12'h405; data[7:0]={2'b10,preset_index};
        end else if (prev_deemph!=deemph && !block_taps) begin
            dest=12'h402; length=3;
            data={2'b0,deemph[17:12],2'b0,deemph[11:6],2'b0,deemph[5:0]};
        end else if (prev_limits!=peer_limits) begin
            dest=12'h406; length=2;
            data[15:0]={2'b0,peer_limits[11:6],2'b0,peer_limits[5:0]};
        end else if (prev_eval!=eq_control && (!evaluating || posted==NONE)) begin
            dest=12'h006; data[2:0]=eq_control;
        end else if (prev_tx_margin!=tx_margin) begin
            dest=12'h408; data[2:0]=tx_margin;
        end else if ((prev_margin!=margin_levels || |resets) && posted==NONE) begin
            // PIPE 5.1 Table 8-5. Commit Start/Stop last, offset last on
            // an in-flight step change. Counter resets only need address 0.
            if (prev_margin[0]!=margin_levels[0]) begin
                dest=1; length=2; data[15:0]={start_control,margin_control[11:4]};
            end else begin
                length=prev_margin==margin_levels ? 1 : 2;
                data[15:0]={margin_control[11:4],start_control};
            end
        end else length=0;
    end
    always @* begin
        m2p=0;
        case (tx_state)
            IDLE: if (ack_pending) m2p={ACK,4'b0};
                  else if (read_pending) m2p={RESPONSE,4'b0};
            WRITE_CMD: m2p={left==1 ? COMMIT : WRITE,addr[11:8]};
            WRITE_ADDR: m2p=addr[7:0];
            WRITE_DATA: m2p=payload[7:0];
            READ_DATA: m2p=saved_read;
            default: ;
        endcase
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx_state<=IDLE; waiting<=0; reset_pending<=0; clear_eval<=0; clear_phase<=0; invalid<=0;
            addr<=0; left<=0; payload<=0; saved_read<=0; posted<=NONE;
            count_reset<=0; prev_deemph<=1; prev_limits<=0; prev_margin<=0; prev_tx_margin<=0;
            prev_align<=0; prev_polarity<=0; prev_eval<=0;
        end else if (bus_ready) begin
            if (preset_reply || cleared || (commit_in && ((posted==FOM && written[10]) ||
                (posted==MARGIN && written[0] && |updated[1:0])))) posted<=NONE;
            if (eval_reject) invalid<=1;
            // A cancelled evaluation still returns a posted result.
            // Preserve both falling edges even across a stalled write ACK.
            if (prev_eval[0] && !eval_req) clear_eval<=1;
            if (prev_eval[1] && !eval_phase) clear_phase<=1;
            count_reset<=resets[1] ? resets : 0;
            if (elastic_reset) reset_pending<=1;
            if (ack_in) begin
                waiting<=0;
                // PIPE Table 8-5. Periodic counter reports can precede
                // the PHY's Write Ack. Only the following zero confirms it.
                if (waiting && posted==CLEAR_ACK) posted<=CLEAR;
            end
            case (tx_state)
                IDLE: if (read_out) begin
                    saved_read<=read_byte;
                    tx_state<=READ_DATA;
                // Do not start new MAC writes during a handover. The
                // PHY still needs our FS/LF ACK before PhyStatus (§8.28.2).
                end else if (rate_ready && !ack_pending && !waiting && length!=0) begin
                    tx_state<=WRITE_CMD; addr<=dest; payload<=data; left<=length;
                    case (dest)
                        12'h008: begin prev_align<=align_blocks; reset_pending<=0; end
                        12'h003: prev_polarity<=polarity;
                        12'h402: prev_deemph<=deemph;
                        12'h405: posted<=PRESET;
                        12'h406: prev_limits<=peer_limits;
                        12'h006: begin
                            prev_eval<=eq_control;
                            clear_eval<=0; clear_phase<=0;
                            if (evaluating) begin posted<=FOM; invalid<=0; end
                        end
                        12'h408: prev_tx_margin<=tx_margin;
                        12'h000,12'h001: begin
                            if (prev_margin!=margin_levels) posted<=MARGIN;
                            else if (resets==1) posted<=CLEAR_ACK;
                            prev_margin<=margin_levels;
                            count_reset<=0;
                        end
                        default: ;
                    endcase
                end
                WRITE_CMD: tx_state<=WRITE_ADDR;
                WRITE_ADDR: tx_state<=WRITE_DATA;
                WRITE_DATA: begin
                    if (left==1) begin tx_state<=IDLE; waiting<=1; end
                    else begin
                        left<=left-1'b1; addr<=addr==1 ? 0 : addr+1'b1;
                        payload<=payload>>8; tx_state<=WRITE_CMD;
                    end
                end
                READ_DATA: tx_state<=IDLE;
                default: ;
            endcase
        end
    end
endmodule
