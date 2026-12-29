// Base 5.0 4.2.13, 7.7.7 and PIPE 5.1 8.29. One independent error
// sampler per lane, with counts reported by the PHY.
module pcie_margin #(
    parameter bit ROOT_PORT=0,
    parameter int LANES=4,
    parameter int GEN4_TIME_STEPS=32, GEN4_TIME_RANGE=20, GEN4_VOLT_STEPS=32, GEN4_VOLT_RANGE=5,
    parameter int GEN5_TIME_STEPS=32, GEN5_TIME_RANGE=20, GEN5_VOLT_STEPS=32, GEN5_VOLT_RANGE=5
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
    // PIPE 5.1 lists the receiver characteristics separately for 16
    // and 32 GT/s. All lanes of a component report the same profile.
    function automatic bit profile_ok(input int ts, tr, vs, vr, input bit optional_voltage);
        return ts>=8 && ts<=63 && tr>=20 && tr<=50 &&
               ((optional_voltage && vs==0) || (vs>=32 && vs<=127 && vr>=5 && vr<=50));
    endfunction
    if (!profile_ok(GEN4_TIME_STEPS,GEN4_TIME_RANGE,GEN4_VOLT_STEPS,GEN4_VOLT_RANGE,1'b1) ||
        !profile_ok(GEN5_TIME_STEPS,GEN5_TIME_RANGE,GEN5_VOLT_STEPS,GEN5_VOLT_RANGE,1'b0))
        initial $fatal(1,"Invalid PIPE receiver margin steps or range");

    wire [5:0] time_steps=gen==5 ? GEN5_TIME_STEPS[5:0] : GEN4_TIME_STEPS[5:0];
    wire [5:0] time_range=gen==5 ? GEN5_TIME_RANGE[5:0] : GEN4_TIME_RANGE[5:0];
    wire [6:0] volt_steps=gen==5 ? GEN5_VOLT_STEPS[6:0] : GEN4_VOLT_STEPS[6:0];
    wire [6:0] volt_range=gen==5 ? GEN5_VOLT_RANGE[6:0] : GEN4_VOLT_RANGE[6:0];
    wire voltage=volt_steps!=0;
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
    wire too_far=timing ? arg[5:0]>time_steps : !voltage || arg[6:0]>volt_steps;
    wire [7:0] response={2'b00,kind,RX_ID};
    assign tx_cmd=ROOT_PORT ? {arg,control[6:0]} : {8'h9c,7'h38};
    logic [1:0] phase, execution;
    logic have_step, clear_seen, clear_pending, ended, limit_set;
    logic [11:0] held;
    wire clearing=held[3:2]==1;
    wire wait_clear=clearing && !clear_done;
    wire setting=have_step && execution==SETUP;
    logic [7:0] info;
    always @* begin
        case (arg)
            8'h88: info=voltage ? 8'h17 : 8'h14;
            8'h89: info={1'b0,volt_steps};
            8'h8a: info={2'b0,time_steps};
            8'h8b: info={2'b0,time_range};
            8'h8c: info=voltage ? {1'b0,volt_range} : 0;
            // Base 5.0 Table 8-11 resets the count on a new step.
            // The PHY can still be reporting the previous offset.
            8'h8f: info=setting ? 0 : {1'b0,samples};
            8'h90: info=8'(LANES-1);
            default: info=0;
        endcase
    end
    logic [5:0] limit, snapshot;
    logic [8:0] last_step;
    logic [2:0] start_gen;
    logic [16:0] elapsed;
    wire changed=!have_step || last_step!={timing,offset};
    wire enabled=in_l0 && gen>=4;
    wire local_cmd=enabled && addressed;
    wire clear_req=local_cmd && clear && !clear_seen;
    wire cleared=clear_seen && !clear_pending && !clearing;
    wire new_step=local_cmd && step && changed && !ended;
    wire terminate=(have_step || clearing || clear_pending) &&
                   (gen!=start_gen || !(in_l0 || in_recovery));
    // Withdraw queued work on the arbitration edge itself. A write
    // already captured by PIPE still runs through ACK and its report.
    assign phy_control=rst_n && dl_active && !terminate ? held : 0;
    // Base 5.0 4.2.13.2. At +20300 ppm, 98000 ticks take 99.9894 ms,
    // leaving time to publish the registered status before 100 ms.
    wire expired=setting && tick_us && elapsed==17'd97999 && !new_step;
    wire settled=phase==IDLE || phase==RUN;
    // A terminal over-limit result requires the PHY's final counts.
    wire [1:0] result=phase==STOP && execution==EXCEEDED ? ACTIVE : execution;
    wire [5:0] count=result==ACTIVE ? errors : result==EXCEEDED ? snapshot : 0;
    wire turn=last_step[8:7]!={timing,offset[7]};
    wire [8:0] request=new_step ? {timing,offset} : last_step;

    always_ff @(posedge clk) begin
        if (!rst_n || !dl_active) begin
            phase<=!rst_n || (margin_idle && !clearing) ? IDLE : STOP;
            execution<=SETUP; have_step<=0; clear_seen<=0; clear_pending<=0;
            start_gen<=0; ended<=0; limit_set<=0;
            held<=0; status<=0; limit<=4; elapsed<=0; snapshot<=0; last_step<=0;
        end else if (terminate) begin
            // A retained control register must not restart the previous
            // step after a sleep transition or a change of line rate.
            held<=0; status<=0; have_step<=0; ended<=step && !changed;
            clear_seen<=0; clear_pending<=0; limit_set<=0;
            phase<=STOP;
        end else begin
            // A step retained through Recovery keeps its limit. A new
            // step uses four unless a limit was set in this L0 (4.2.13.2).
            if (!in_l0) limit_set<=0;
            if (!step || last_step!={timing,offset}) ended<=0;
            held[3:2]<={1'b0,wait_clear};
            clear_seen<=clear && addressed && (clear_seen || enabled);
            if (clearing && clear_done) snapshot<=0;
            // The Retimer can acknowledge a broadcast Clear before the
            // local PHY has finished Start or Stop (Base 5.0 4.2.13.2).
            if (clear_req && !have_step) start_gen<=gen;
            // A fresh command needs a reset dispatched after its arrival.
            // An older report can only finish the reset already in flight.
            if (clear_req) clear_pending<=1;
            // Recovery.Idle also carries a Control SKP just before SDS.
            if (gen>=4 && remote) begin
                if (rx_valid) status<={rx_cmd[14:7],1'b0,rx_cmd[6:0]};
            end else if (enabled && no_cmd) status<=16'h9c38;
            // Keep a retained result visible during same-speed Recovery.
            else if (step && addressed && !changed) status<={result,count,response};
            else if (local_cmd) begin
                if (kind==1 && arg>=8'h88 && arg<=8'h90) status<={info,response};
                if (kind==2 && arg[7:6]==3) begin
                    limit<=arg[5:0]; limit_set<=1; status<={arg,response};
                end
                if ((normal && phase==IDLE) || (clear && cleared)) status<={arg,response};
                if (new_step) status<={8'h40,response};
            end
            // The 100 ms budget includes any outstanding Stop. Keep the
            // requested offset even if software reads another report.
            if (setting && tick_us) elapsed<=elapsed+1'b1;
            if (new_step) begin
                if (!limit_set) limit<=4;
                last_step<={timing,offset}; have_step<=1; start_gen<=gen;
                execution<=too_far ? NAK : SETUP; elapsed<=0;
            end
            if (local_cmd && normal) have_step<=0;
            // A Retimer may have acknowledged the next Normal command.
            // Keep Start and its mode intact until the local Clear finishes.
            if (phase==STOP && !wait_clear) held<=0;
            if (phase==STOP && margin_idle && !clearing) begin
                phase<=IDLE;
                if (execution==EXCEEDED) snapshot<=errors;
            end
            // Once stopped, a held Normal must let the queued Clear run.
            if ((local_cmd && normal && (phase!=IDLE || !clear_pending)) || expired ||
                (new_step && (too_far || (turn && phase==RUN) || phase==START))) begin
                if (expired) execution<=NAK;
                if (!wait_clear) held<=0;
                if (phase==START || phase==RUN) phase<=STOP;
            end else if (phase==START) begin
                if (phy_status[1]) begin
                    phase<=STOP; held<=0; execution<=NAK;
                end else if (phy_status[0]) begin phase<=RUN; execution<=ACTIVE; end
            end else if (settled && !clearing) begin
                // A later step can be rejected or cancelled before Start.
                // Complete the older Clear first, resuming it in L0.
                if (clear_pending || clear_req) begin
                    if (enabled) begin
                        held[2]<=1; clear_pending<=0;
                    end
                end else if (new_step || setting) begin
                    held<={request[7:0],2'b11,request[8],1'b1};
                    phase<=START;
                end else if (phase==RUN && errors>limit) begin
                    execution<=EXCEEDED; held<=0; phase<=STOP;
                end
            end
        end
    end
endmodule
