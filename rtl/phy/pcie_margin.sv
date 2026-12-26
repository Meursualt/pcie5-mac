// Base 5.0 4.2.13, 7.7.7 and PIPE 5.1 8.29. One independent error
// sampler per lane, with counts reported by the PHY.
module pcie_margin #(
    parameter bit ROOT_PORT=0,
    parameter int LANES=4,
    parameter logic [5:0] TIME_STEPS=32, TIME_RANGE=20,
    parameter logic [6:0] VOLT_STEPS=32, VOLT_RANGE=5
) (
    input  logic clk, rst_n, tick_us, dl_active, in_l0, in_recovery, retimer,
    input  logic [2:0] gen,
    input  logic [15:0] control,
    output logic [15:0] status,
    input  logic rx_valid,
    input  logic [14:0] rx_cmd,
    output logic [14:0] tx_cmd,
    output logic [11:0] phy_control,
    input  logic [1:0] phy_status,
    input  logic clear_done, margin_idle,
    input  logic [6:0] samples,
    input  logic [5:0] errors
);
    localparam logic [2:0] RX_ID=ROOT_PORT ? 1 : 6;
    localparam logic [1:0] IDLE=0, START=1, RUN=2, STOP=3;
    localparam logic [1:0] EXCEEDED=0, SETUP=1, ACTIVE=2, NAK=3;
    wire [7:0] arg=control[15:8];
    wire [2:0] kind=control[5:3], target=control[2:0];
    wire no_cmd=control==16'h9c38;
    wire normal=kind==2 && arg==8'h0f;
    wire clear=kind==2 && arg==8'h55;
    wire remote=ROOT_PORT && ((target>=2 && target<=5) ||
                (retimer && target==0 && (no_cmd || normal || clear)));
    wire addressed=!control[6] && (target==RX_ID || (target==0 && (normal || clear)));
    wire step=kind==3 || kind==4;
    wire timing=kind==3;
    wire [7:0] offset=timing ? {!arg[6],1'b0,arg[5:0]} : arg;
    wire too_far=timing ? arg[5:0]>TIME_STEPS : arg[6:0]>VOLT_STEPS;
    wire [7:0] response={2'b00,kind,RX_ID};
    assign tx_cmd=ROOT_PORT ? {arg,control[6:0]} : {8'h9c,7'h38};
    logic [7:0] info;
    always @* begin
        case (arg)
            8'h88: info=8'h17;
            8'h89: info={1'b0,VOLT_STEPS};
            8'h8a: info={2'b0,TIME_STEPS};
            8'h8b: info={2'b0,TIME_RANGE};
            8'h8c: info={1'b0,VOLT_RANGE};
            8'h8f: info={1'b0,samples};
            8'h90: info=8'(LANES-1);
            default: info=0;
        endcase
    end
    logic [1:0] phase, execution;
    logic [5:0] limit, snapshot;
    logic [8:0] last_step;
    logic have_step, clearing, cleared, ended;
    logic [2:0] start_gen;
    logic [16:0] elapsed;
    wire changed=!have_step || last_step!={timing,offset};
    wire enabled=in_l0 && gen>=4;
    wire local_cmd=enabled && addressed;
    wire new_step=local_cmd && step && changed;
    wire terminate=have_step && (gen!=start_gen || !(in_l0 || in_recovery));
    wire expired=tick_us && elapsed==99998;
    wire [5:0] count=execution==ACTIVE ? errors : execution==EXCEEDED ? snapshot : 0;
    wire settled=phase==IDLE || phase==RUN;

    always_ff @(posedge clk) begin
        if (!rst_n || !dl_active) begin
            phase<=!rst_n || margin_idle ? IDLE : STOP;
            execution<=SETUP; have_step<=0; clearing<=0; cleared<=0;
            start_gen<=0; ended<=0;
            phy_control<=0; status<=0; limit<=4; elapsed<=0; snapshot<=0; last_step<=0;
        end else if (terminate) begin
            // A retained control register must not restart the previous
            // step after a sleep transition or a change of line rate.
            phy_control<=0; status<=0; have_step<=0; ended<=step && !changed;
            clearing<=0; cleared<=0; limit<=4;
            phase<=STOP;
        end else begin
            if (!step || last_step!={timing,offset}) ended<=0;
            phy_control[3:2]<=0;
            if (!clear || !addressed) cleared<=0;
            if (clearing && clear_done) begin clearing<=0; cleared<=1; snapshot<=0; end
            if (enabled && remote) begin
                if (rx_valid) status<={rx_cmd[14:7],1'b0,rx_cmd[6:0]};
            end else if (enabled && no_cmd) status<=16'h9c38;
            else if (local_cmd) begin
                if (kind==1 && arg>=8'h88 && arg<=8'h90) status<={info,response};
                if (kind==2 && arg[7:6]==3) begin
                    limit<=arg[5:0]; status<={arg,response};
                end
                if ((normal && phase==IDLE) || (clear && cleared)) status<={arg,response};
                if (step && !ended) status<={changed ? 8'h40 : {execution,count},response};
            end
            if (settled && !clearing) begin
                if (local_cmd && normal) begin
                    have_step<=0;
                    if (phase==RUN) begin phy_control<=0; phase<=STOP; end
                end else if (local_cmd && clear && !cleared) begin
                    phy_control[2]<=1; clearing<=1;
                end else if (phase==RUN && new_step &&
                          (too_far || last_step[8:7]!={timing,offset[7]})) begin
                    phy_control<=0; phase<=STOP;
                end else if (new_step && !ended) begin
                    last_step<={timing,offset}; have_step<=1; start_gen<=gen;
                    if (too_far) execution<=NAK;
                    else begin
                        phy_control<={offset,2'b11,timing,1'b1};
                        phase<=START; execution<=SETUP; elapsed<=0;
                    end
                end else if (phase==RUN && errors>limit) begin
                    snapshot<=errors; execution<=EXCEEDED;
                    phy_control<=0; phase<=STOP;
                end
            end else if (phase==START) begin
                if (tick_us) elapsed<=elapsed+1'b1;
                if (phy_status[1] || expired) begin
                    phase<=STOP; phy_control<=0; execution<=NAK;
                end else if (phy_status[0]) begin phase<=RUN; execution<=ACTIVE; end
            // A delayed Start response is not the Stop acknowledgement.
            end else if (phase==STOP && margin_idle) begin
                phase<=IDLE;
                if (execution==EXCEEDED && errors>snapshot) snapshot<=errors;
            end
        end
    end
endmodule
