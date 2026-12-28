// Determine a stable Polling.Compliance setting on entry. The load-board
// sequence advances only on passive entries, not on software or TS requests.
module pcie_compliance #(
    parameter int LANES=4, MAX_GEN=5
) (
    input  logic clk, rst_n, start, poll_config, in_poll,
    input  logic enter_compliance, modified_compliance, compliance_sos,
    input  logic [3:0] compliance_preset,
    input  logic [2:0] target_speed,
    input  logic [LANES-1:0] peer_request,
    input  logic [80*LANES-1:0] last_ts,
    output logic [2:0] requested_gen, test_gen,
    output logic [4*LANES-1:0] test_preset,
    output logic [LANES-1:0] jitter,
    output logic forced, passive, modified, sos, from_peer
);
    import pcie_pkg::*;
    localparam logic [5:0] MAX_SETTING=MAX_GEN==5 ? 54 : MAX_GEN==4 ? 34 :
                                      MAX_GEN==3 ? 14 : MAX_GEN==2 ? 3 : 1;
    logic [5:0] setting;
    logic [3:0] preset, jitter_index;
    logic [7:0] peer_rates;
    logic [LANES-1:0] seen;
    logic [LANES*16-1:0] saved;
    wire [LANES*16-1:0] hints;
    wire [LANES-1:0] candidates=seen | peer_request;
    assign from_peer=|candidates;
    for (genvar i=0;i<LANES;i++) begin : retain
        wire [15:0] record={last_ts[80*i+48+:8],last_ts[80*i+32+:8]};
        assign hints[16*i+:16]=peer_request[i] ? record : saved[16*i+:16];
        always_ff @(posedge clk) begin
            if (!rst_n || !in_poll) seen[i]<=0;
            else if (peer_request[i]) begin
                saved[16*i+:16]<=record; seen[i]<=1;
            end
        end
    end
    wire from_load=!from_peer && !enter_compliance;
    always @* begin
        peer_rates=0;
        for (int i=LANES-1;i>=0;i--)
            if (candidates[i]) peer_rates=hints[i*16+:8];
        requested_gen=setting==1 ? 1 : setting<=3 ? 2 : setting<=14 ? 3 : setting<=34 ? 4 : 5;
        jitter_index=0;
        if (setting<=3) preset=setting==3 ? 0 : 1;
        else if (setting<=14) preset=4'(setting-4);
        else if (setting<=25) preset=4'(setting-15);
        else if (setting<=34) begin preset=4; jitter_index=4'(setting-25); end
        else if (setting<=45) preset=4'(setting-35);
        else begin preset=4; jitter_index=4'(setting-45); end
        if (enter_compliance) begin
            requested_gen=target_speed;
            preset=target_speed==2 ? 4'(compliance_preset==1) :
                   compliance_preset<=10 ? compliance_preset : 4;
        end
        if (from_peer) begin
            requested_gen=max_rate(rate_mask(MAX_GEN[2:0]) & peer_rates[5:1]);
            preset=requested_gen==2 ? 4'(peer_rates[6]) : 4;
        end
    end
    always_ff @(posedge clk) begin
        if (!rst_n || poll_config) begin
            setting<=1; test_gen<=1; test_preset<=0; jitter<=0;
            forced<=0; passive<=0; modified<=0; sos<=0;
        end else if (start) begin
            // A peer can select the rate while Enter Compliance still
            // controls exit and the eight EIOS (Base 5.0 4.2.6.2.2).
            forced<=enter_compliance;
            passive<=from_load;
            modified<=from_peer || (enter_compliance && modified_compliance);
            sos<=compliance_sos;
            test_gen<=requested_gen;
            if (from_load) setting<=setting==MAX_SETTING ? 1 : setting+1'b1;
            for (int i=0;i<LANES;i++) begin
                test_preset[4*i+:4]<=candidates[i] && requested_gen>=3 &&
                    hints[16*i+15] ? hints[16*i+11+:4] : preset;
                jitter[i]<=from_load && (jitter_index==1 || jitter_index==4'(2+i%8));
            end
        end
    end
endmodule
