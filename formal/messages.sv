// Base 5.0 sections 2.2.8, 2.3.1 and 5.3.3. The packet length
// check at the TL entrance precedes this Message decoder.
module proof_messages (
    input logic clk, rst_n, dl_up, message_valid, old_post, turn_off, quiescent, ready, reject,
    input logic [15:0] bdf,
    input logic [159:0] message,
    input logic [2:0] report
);
    wire [15:0] key={message[7:0],message[63:56]};
    wire [7:0] code=key[7:0];
    wire not_tc0=|message[14:12];
    logic ignore_msg, tc0, for_rp, for_ep;
    always_comb begin
        case (key)
            16'h3440,16'h3441,16'h3443,16'h3444,16'h3445,16'h3447,16'h3448: ignore_msg=1;
            default: ignore_msg=code==8'h7f && message[2:0]!=1 && message[2:0]<5;
        endcase
        case (code)
            0,8'h14,8'h18,8'h19,8'h1b,8'h30,8'h31,8'h33,8'h50: tc0=1;
            default: tc0=code>=32 && code<=39;
        endcase
        case (key)
            16'h3018,16'h351b,16'h3030,16'h3031,16'h3033: for_rp=1;
            default: for_rp=key>=16'h3420 && key<=16'h3427;
        endcase
        case (key)
            16'h3300,16'h3414,16'h3319,16'h7450: for_ep=1;
            default: for_ep=0;
        endcase
    end
    logic started=0;
    always_ff @(posedge clk) started<=1;
    always_comb if (!started) assume(!rst_n);
    for (genvar rp=0;rp<2;rp++) begin : role
        wire [3:0] intx;
        wire [9:0] slot_power;
        wire [2:0] remote_errors;
        wire pme, unsupported_msg, malformed_msg, silent_msg, valid, turn_off_ack, turn_off_seen;
        wire [15:0] pme_id;
        wire [127:0] packet;
        wire aspm_reject=rp && reject;
        pcie_messages #(.ROOT_PORT(rp)) dut(.*);

        wire wrong_size=!rp && key==16'h7450 && {message[17:16],message[31:24]}!=1;
        wire malformed=message_valid && ((not_tc0 && tc0) || wrong_size);
        wire accept=message_valid && !malformed && !(message[6] && message[22]);
        wire supported=rp ? for_rp : for_ep;
        wire [2:0] signals={key==16'h3033,key==16'h3031,key==16'h3030};
        logic [3:0] levels;
        logic [9:0] limit;
        // Freeze the remaining members at the first grant. New classes
        // participate in the next selection after these have been served.
        logic [2:0] pending, due;
        wire [2:0] group=due!=0 ? due : pending;
        wire [2:0] serve=group>=4 ? 4 : group>=2 ? 2 : group;
        wire [7:0] error_code=serve==4 ? 8'h33 : serve==2 ? 8'h31 : 8'h30;
        // Track a request for PME_Turn_Off (RP) or PME_TO_Ack (EP)
        // independently of the RTL power queue and the error arbiter.
        logic previous_turn, waiting;
        wire enqueue=rp ? turn_off && !previous_turn : accept && key==16'h3319;
        wire power_msg=dl_up && waiting && quiescent && !aspm_reject && pending==0;
        always_ff @(posedge clk) begin
            previous_turn<=rst_n && turn_off;
            if (!rst_n || !dl_up || (ready && power_msg)) waiting<=0;
            else if (enqueue) waiting<=1;
        end
        always_ff @(posedge clk) begin
            if (!rst_n || !dl_up) begin
                levels<=0;
                limit<=0;
                pending<=0; due<=0;
            end else if (rp) begin
                for (int i=0;i<4;i++)
                    if (accept && !old_post) begin
                        if (key==16'h3420+16'(i)) levels[i]<=1;
                        if (key==16'h3424+16'(i)) levels[i]<=0;
                    end
            end else begin
                if (accept && key==16'h7450) limit<=message[137:128];
                if (ready) due<=group^serve;
                pending<=(ready ? pending^serve : pending) | report;
            end
        end
        // Count other error grants, not PCLKs. Each pending severity
        // must be served within four grants even with continuous refills.
        if (!rp) for (genvar i=0;i<3;i++) begin : latency
            logic [2:0] skipped;
            wire [2:0] budget=due[i] ? 3'($countones(due>>i)) :
                                3'($countones(due)+3-i);
            always_ff @(posedge clk) begin
                if (!rst_n || !dl_up || !pending[i] || (ready && serve[i])) skipped<=0;
                else if (ready) skipped<=skipped+1'b1;
            end
            always_comb if (started) begin
                assert(pending[i] || skipped==0);
                if (pending[i]) assert({1'b0,skipped}+budget<=4);
                if (i==0) cover(dl_up && ready && skipped==3 && serve[i]);
            end
        end
        always_comb if (started) begin
            assert(malformed_msg==malformed);
            assert(silent_msg==(message_valid && ignore_msg));
            assert(unsupported_msg==(message_valid && !malformed && !ignore_msg && !supported));
            assert(remote_errors==(rp && accept ? signals : 0));
            assert(pme==(rp && accept && key==16'h3018));
            if (pme) assert(pme_id=={message[39:32],message[47:40]});
            assert(intx==levels && slot_power==limit);
            assert(dut.pending==pending);
            assert(waiting==dut.power_queued);
            assert(valid==(power_msg || (dl_up && (aspm_reject || pending!=0))));
            if (power_msg || (dl_up && aspm_reject)) begin
                assert(packet=={64'b0,aspm_reject ? 8'h14 : rp ? 8'h19 : 8'h1b,
                               8'b0,bdf[7:0],bdf[15:8],24'b0,aspm_reject ? 8'h34 : rp ? 8'h33 : 8'h35});
            end
            cover(rst_n && waiting && dl_up && !quiescent && valid && ready);
            cover(rst_n && power_msg && ready);
            if (!rp) begin
                cover(rst_n && waiting && dl_up && quiescent && pending!=0 && ready);
                assert(due=={1'b0,dut.remaining} && (due & ~pending)==0);
            end
            if (!rp && dl_up && pending!=0) begin
                assert(packet=={64'b0,error_code,8'b0,bdf[7:0],bdf[15:8],24'b0,8'h30});
            end
            if (rp) begin
                assert(pending==0);
                cover(intx==15 && old_post && accept && key==16'h3424);
                cover(pme && old_post);
            end else begin
                cover(slot_power==10'h3ff && malformed && key==16'h7450);
                cover(pending==7 && ready && dl_up && report[2]);
            end
        end
    end
endmodule
