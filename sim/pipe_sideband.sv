// Model the PHY side of a lane's PIPE message bus. Handle committed
// register groups, return FOM and acknowledge margin start/change/stop.
module pipe_sideband #(
    parameter int REJECT_EVALS=0, PIN=0, SAMPLE_BITS=0,
    parameter bit DYNAMIC_PRESETS=0
) (
    input logic clk, rst_n, link_up,
    input logic [2:0] gen,
    input logic [7:0] m2p,
    output logic [7:0] p2m,
    output logic polarity, limits_ready
);
    timeunit 1ns;
    timeprecision 1ps;
    bit chain;
    int chain_pin, operation;
    time report_at;
    initial chain=$value$plusargs("margin_chain=%d",chain_pin);
    final if (chain && PIN==chain_pin && operation!==7)
        $fatal(1,"expected seven margin commits, saw %0d",operation);

    bit [1:0] phase;
    bit [1:0] group;
    bit [11:0] addr;
    bit commit, ack, fom, report, clear, waiting;
    bit [7:0] control0, control1, old0, old1;
    bit [3:0] left;
    bit [71:0] response;
    int evaluations[3:5];
    bit [17:0] taps;
    bit evaluating;
    // Distinct full-swing models for each data rate and alternating pins.
    wire [5:0] fs=6'(32+8*(gen-3)+4*(PIN%2));
    wire [5:0] lf=6'(10+2*(gen-3)+2*(PIN%2));
    // Odd pins use the alternative Gen3/4 TX status addresses.
    wire [11:0] limit_addr=gen==5 ? 12'h00c :
                           PIN%2!=0 ? (gen==3 ? 12'h403 : 12'h405) :
                                      (gen==3 ? 12'h006 : 12'h008);
    bit [2:0] announced, announcing;
    bit [3:0] queries;
    bit reply;
    bit [3:0] requested;
    assign limits_ready=!DYNAMIC_PRESETS || gen<3 || announced==gen;
    function automatic logic [17:0] preset(input logic [3:0] index, input int swing, low);
        int pre, post;
        pre=0; post=0;
        case (index)
            0: post=(swing+2)/4;
            1: post=(7*swing+20)/40;
            2: post=(swing+2)/5;
            3: post=(swing+4)/8;
            5: pre=(swing+5)/10;
            6: pre=(swing+4)/8;
            7: begin pre=(swing+5)/10; post=(swing+2)/5; end
            8: begin pre=(swing+4)/8; post=pre; end
            9: pre=(7*swing+20)/40;
            10: post=(swing-low)/2;
        endcase
        return {6'(post),6'(swing-pre-post),6'(pre)};
    endfunction
    wire [17:0] answer=preset(requested,fs,lf);
    // Model the full 20-PCLK polarity correction delay (PIPE 5.1 §8.17).
    bit polarity_request;
    bit [19:0] polarity_pipe;
    assign polarity=polarity_pipe[19];
    wire [7:0] next0=addr==0 ? m2p : control0;
    wire [7:0] next1=addr==1 ? m2p : control1;
    // Base 5.0 Table 8-11. Model a sampler testing every serial bit.
    // Recompute the log code only on crossing the next threshold.
    bit [6:0] sample_code, reported;
    if (SAMPLE_BITS>0) begin : sampler
        longint unsigned tested, threshold;
        wire [63:0] total=tested+64'(SAMPLE_BITS);
        always @(posedge clk) begin
            if (!rst_n || (phase==2 && commit && addr<=1 && next0[3])) begin
                tested<=0; threshold<=1; sample_code<=0;
            end else if (old0[0] && sample_code!=127) begin
                tested<=total;
                if (total>=threshold) begin
                    int code;
                    code=$rtoi(3.0*$ln(total)/$ln(2.0));
                    sample_code<=7'(code);
                    threshold<=longint'($ceil(2.0**((code+1)/3.0)));
                end
            end
        end
    end

    always @(posedge clk) begin
        if (!rst_n || !link_up)
            for (int g=3;g<=5;g++) evaluations[g]<=0;
        if (!rst_n) begin
            phase<=0; ack<=0; fom<=0; report<=0; clear<=0; waiting<=0; reported<=0;
            operation<=0; report_at<=0;
            group<=0; taps<=1; evaluating<=0;
            announced<=0; announcing<=0; queries<=0; reply<=0;
            polarity_request<=0; polarity_pipe<=0;
            left<=0; p2m<=0; control0<=0; control1<=0; old0<=0; old1<=0;
        end else begin
            polarity_pipe<={polarity_pipe[18:0],polarity_request};
            if (gen<3) begin announced<=0; queries<=0; end
            case (phase)
                0: if (m2p[7:4]==1 || m2p[7:4]==2) begin
                    commit<=m2p[7:4]==2; addr[11:8]<=m2p[3:0]; phase<=1;
                end else if (m2p==8'h50) begin
                    waiting<=0;
                    if (announcing!=0) begin announced<=announcing; announcing<=0; end
                end
                1: begin addr[7:0]<=m2p; phase<=2; end
                2: begin
                    phase<=0;
                    if (addr==0) control0<=m2p;
                    if (addr==1) control1<=m2p;
                    if (addr==12'h402) taps[5:0]<=m2p[5:0];
                    if (addr==12'h403) taps[11:6]<=m2p[5:0];
                    if (addr==12'h404) taps[17:12]<=m2p[5:0];
                    if (addr<=1 && !commit) group[addr[0]]<=1;
                    if (commit) begin
                        group<=0;
                        ack<=1;
                        if (addr==3) polarity_request<=m2p[1];
                        if (addr==12'h405) begin
                            if (!DYNAMIC_PRESETS || !limits_ready || waiting || reply ||
                                queries>=11 || m2p!=128+11*(gen-3)+queries)
                                $fatal(1,"preset query Gen%0d index %h position %0d",gen,m2p,queries);
                            requested<=queries; queries<=queries+1'b1; reply<=1;
                        end
                        if (addr==6) begin
                            evaluating<=m2p[0];
                            if (m2p[0]) begin
                                if (evaluating || !m2p[1]) $fatal(1,"missing evaluation handshake");
                                if (gen<3 || !link_up) $fatal(1,"FOM outside high-speed link training");
                                fom<=1; evaluations[gen]<=evaluations[gen]+1;
                            end
                        end
                        if (chain && addr<=1) begin
                            // Observe committed PIPE writes, independently of the CSR path.
                            if (PIN!=chain_pin || report || clear || waiting)
                                $fatal(1,"margin ordering pin=%0d operation=%0d",PIN,operation);
                            case (operation)
                                0: if ({next1,next0}!==16'h820f) $fatal(1,"expected timing Start");
                                1,2,3: if ({next1,next0}!==16'h8207) $fatal(1,"expected active Clear");
                                4: if ({next1,next0}!==0) $fatal(1,"expected Stop");
                                5,6: if ({next1,next0}!==4) $fatal(1,"expected idle Clear");
                                default: $fatal(1,"extra margin write");
                            endcase
                            // Delay the result, never the Write_ACK. A second command
                            // arrives after two 14 us software intervals.
                            case (operation)
                                1,3: report_at<=$time+35us;
                                2: report_at<=$time+10us;
                                4: report_at<=$time+28us;
                                5: report_at<=$time+40us;
                                default: report_at<=0;
                            endcase
                            operation<=operation+1;
                        end
                        if (addr<=1) begin
                            old0<=next0; old1<=next1;
                            if (next0[0]!=old0[0] || next1!=old1) begin
                                if (next0[0]!=old0[0] ? (addr!=0 || group!=2) :
                                    (addr!=1 || group!=1)) $fatal(1,"margin commit order");
                                if (next0[0] && next0[3:2]!=3) $fatal(1,"counters not cleared");
                                if (!next0[0] && next0!=0) $fatal(1,"stop controls");
                                report<=1;
                            end else if (next0[2]) begin
                                if (addr!=0 || group!=0 || next0[3]) $fatal(1,"error clear group");
                                clear<=1;
                            end
                        end
                    end
                end
            endcase
            p2m<=0;
            if (left!=0) begin
                p2m<=response[7:0]; response<=response>>8; left<=left-1'b1;
            end else if (ack) begin p2m<=8'h50; ack<=0; end
            else if (!waiting && (!limits_ready || reply || fom ||
                     ($time>=report_at && (clear || report || sample_code!=reported)))) begin
                waiting<=1;
                if (!limits_ready) begin
                    // Advertise both limits as one group before PhyStatus.
                    response<={2'b0,lf,limit_addr[7:0]+8'd1,4'h2,limit_addr[11:8],
                               2'b0,fs,limit_addr[7:0],4'h1,limit_addr[11:8]};
                    left<=6; announcing<=gen; queries<=0;
                end else if (reply) begin
                    response<={2'b0,answer[17:12],8'h02,8'h24,2'b0,answer[11:6],8'h01,8'h14,
                               2'b0,answer[5:0],8'h00,8'h14};
                    left<=9; reply<=0;
                end else if (fom) begin
                    response<=(evaluations[gen]<=REJECT_EVALS) ?
                        (DYNAMIC_PRESETS ? 24'h780a20 : 24'h000a20) : 24'hc80a20;
                    left<=3; fom<=0;
                end else if (report) begin
                    // A Start reports zero, a Stop returns the final sample count.
                    reported<=old0[0] ? 0 : sample_code;
                    response<={48'h010020_000210,1'b0,old0[0] ? 7'b0 : sample_code,16'h0110};
                    left<=9; report<=0;
                end else begin
                    // Both a counter update and Clear Error Log preserve samples.
                    reported<=sample_code;
                    response<={24'h000220,1'b0,sample_code,16'h0110};
                    left<=6; clear<=0;
                end
            end
        end
    end
endmodule
