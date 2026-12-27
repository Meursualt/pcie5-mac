// Per-lane runs. Intervening SKP and EIEOS ordered sets are transparent
// to consecutive TS qualification (Base 5.0 sections 4.2.4.1 and 4.2.7).
module pcie_ts_watch #(
    parameter int PIPE_WIDTH=32
) (
    input  logic clk, rst_n, clear, legacy, check_retimers,
    input  logic [5:0] state,
    input  logic os_valid, inverted, pad_link, pad_lane,
    input  logic [3:0] os_kind,
    input  logic [79:0] ts,
    input  logic [PIPE_WIDTH/8-1:0] keep, data_k,
    input  logic [PIPE_WIDTH-1:0] data,
    output logic [3:0] run, idles,
    output logic ts2, link_pad, lane_pad, disable_pair,
    output logic [79:0] last
);
    import pcie_pkg::*;
    wire training = os_kind==OS_TS1 || os_kind==OS_TS2;
    // The base consecutive-set rule compares symbol 6 (or 6..9).
    // Qualify other fields only in states which depend on them.
    // A TS2 pair can start in Lanenum.Wait and continue into Complete.
    wire configuring=state==CFG_COMPLETE || (os_kind==OS_TS2 &&
                     (state==CFG_LANE_WAIT || state==CFG_LANE_ACCEPT));
    wire [7:0] rate_fields=configuring || state==RC_CONFIG ? 8'hfe :
                            state==RC_LOCK ? 8'h80 : 8'h00;
    // In Polling.Active only a Compliance Receive TS1 without Loopback
    // belongs to the other run. Polling TS2s qualify by their two PADs.
    wire [7:0] ctrl_fields=configuring ? (check_retimers ? 8'h30 : 8'h00) : 8'h07;
    wire control_ok=state==POLL_ACTIVE ? os_kind==OS_TS2 ||
                    (last[44] && !last[42])==(ts[44] && !ts[42]) :
                    state==POLL_CONFIG || ~|((last[47:40]^ts[47:40]) & ctrl_fields);
    // Loopback.Entry ignores Link and Lane numbers, including PAD.
    wire numbers=pad_link==link_pad && pad_lane==lane_pad && last[23:8]==ts[23:8];
    wire same_ts = ts2==(os_kind==OS_TS2) && (state==LB_ENTRY || numbers) &&
                   last[55:48]==ts[55:48] &&
                   (legacy || last[79:56]==ts[79:56]);
    wire same = same_ts && control_ok && ~|((last[39:32]^ts[39:32]) & rate_fields);
    logic [3:0] idle_d;
    always @* begin
        idle_d=idles;
        for (int i=0;i<PIPE_WIDTH/8;i++)
            if (keep[i]) begin
                if ((legacy && data_k[i]) || data[8*i+:8]!=0) idle_d=0;
                else if (idle_d<8) idle_d=idle_d+1'b1;
            end
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            run<=0; idles<=0; ts2<=0; link_pad<=0; lane_pad<=0; last<=0;
            disable_pair<=0;
        end else if (clear) begin
            run<=0; idles<=0;
        end else begin
            idles<=idle_d;
            if (os_valid && training && !inverted) begin
                ts2<=os_kind==OS_TS2; link_pad<=pad_link; lane_pad<=pad_lane; last<=ts;
                // Disable Scrambling needs two TS2s. Retimer presence and
                // rate identifiers qualify a separate eight-TS2 run.
                disable_pair<=run!=0 && same_ts && ts2 && last[43] && ts[43];
                run<=same ? (run==8 ? run : run+1'b1) : 1;
                idles<=0;
            end else if (os_valid && os_kind!=OS_SKP && os_kind!=OS_CTL && os_kind!=OS_EIEOS) begin
                run<=0;
                if (os_kind!=OS_SDS) idles<=0;
            end else if (|keep) run<=0;
        end
    end
endmodule
