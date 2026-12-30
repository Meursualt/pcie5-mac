// Local Configuration.Linkwidth.Accept and Lanenum.Accept transitions
// (Base 5.0 sections 4.2.6.3.2 and 4.2.6.3.3). Start at arbitrary
// training history. Enumerate all contiguous groups independently.
module proof_width #(parameter int N=16) (
    input logic clk, set_start, finished,
    input logic [2:0] gen,
    input logic [N-1:0] ts2, link_pad, lane_pad,
    input logic [4*N-1:0] run,
    input logic [80*N-1:0] last_ts
);
    import pcie_pkg::*;
    always_comb assume(gen>=1 && gen<=5);
    for (genvar rp=0;rp<2;rp++) begin : role
        wire [5:0] state;
        wire [N-1:0] active;
        wire [7:0] link_id;
        wire [8*N-1:0] lane_id;
        wire [4:0] link_width;
        wire [3:0] lane_base;
        wire reversed;
        pcie_ltssm #(.LANES(N),.ROOT_PORT(rp)) dut(
            .clk,.rst_n(1'b1),.enable(1'b1),.wake_link('0),.retrain('0),.hot_reset('0),.link_disable('0),
            .at_p1(state<=pcie_pkg::DET_REPEAT),.pipe_ready(1'b1),.clock_request(1'b0),.target_pclk('0),
            .pclk_rate('0),.gen,.rx_elec_idle('0),.active,.state,
            .link_id,.lane_id,.link_width,.lane_base,.reversed,
            .target_speed(3'd5),.dl_active('0),.recovery_req('0),.received_dllp('0),
            .disable_bypass('0),.auto_speed_disable('0),.extended_sync('0),.force_eq('0),
            .select_deemphasis('0),.enter_compliance('0),.modified_compliance('0),.compliance_sos('0),
            .compliance_preset('0),.tx_margin('0),.loop_end('0),.pm_rx_pending(1'b0),.framing_error(1'b0),
            .enter_sleep('0),.enter_l2('0),
            .detect_done('0),.detected('0),.rx_valid('0),.os_valid('0),.inverted('0),.ts2,
            .link_pad,.lane_pad,.disable_pair('0),.os_kind('0),.os_tail('0),.run,
            .idles('0),.last_ts,.set_start,.finished,.stream_paused('0),.packet_start('0),
            .sent(OS_TS1),.eq_accepted('0),.setting_error('0));

        wire propose=rp && state==CFG_WIDTH_ACCEPT;
        wire choosing=state==CFG_WIDTH_ACCEPT || state==CFG_LANE_ACCEPT;
        wire [N-1:0] pool=state==CFG_LANE_ACCEPT ? active : dut.echoed;
        wire [N-1:0] heard, usable, anchor, confirmed;
        wire [7:0] number[0:N-1];
        logic [7:0] highest;
        for (genvar i=0;i<N;i++) begin : pin
            assign number[i]=last_ts[80*i+16+:8];
            wire ts1=!ts2[i] && run[4*i+:4]>=2;
            wire matches_link=!link_pad[i] && last_ts[80*i+8+:8]==link_id;
            assign heard[i]=dut.present[i] && ts1 && matches_link;
            assign confirmed[i]=run[4*i+:4]>=2 && ts2[i]==!rp && matches_link &&
                                !lane_pad[i] && number[i]==lane_id[8*i+:8];
            // The initial RP proposal may bridge a silent receiver but
            // needs a responding pin. Renumbering uses only numbered TS1s.
            assign usable[i]=propose ? (heard[i] && lane_pad[i]) || (dut.present[i] && !ts1) :
                             heard[i] && pool[i] && !lane_pad[i] && number[i]<32;
            assign anchor[i]=propose ? heard[i] : number[i]==0 || number[i]==highest;
        end
        always_comb begin
            highest=0;
            for (int i=0;i<N;i++)
                if (usable[i] && number[i]>highest) highest=number[i];
        end

        logic [N-1:0] chosen;
        logic [4:0] width;
        logic [3:0] low;
        logic reverse;
        always_comb begin : reference
            logic [N-1:0] span;
            chosen=0; width=0; low=0; reverse=0;
            // Visit wider groups last, then prefer the lowest pin.
            for (int w=1;w<=N;w*=2)
                for (int i=N-w;i>=0;i--) begin
                    span=N'(((1<<w)-1)<<i);
                    if ((span & usable)==span && |(span & anchor) && (propose || highest>=w-1)) begin
                        chosen=span; width=5'(w); low=4'(i);
                        reverse=!rp && number[i]>number[i+w-1];
                    end
                end
        end

        // An accepted TS2 (EP) or an echoed TS1 (RP) takes priority.
        // With a numbered group, the all-PAD exit cannot also apply.
        wire agreement=(confirmed & active)==active;
        wire change=chosen!=active || reverse!=reversed;
        wire settled=dut.post_count>=(gen<=2 ? 2 : 34);
        wire retry=finished && !agreement && settled && |chosen && change;
        logic check=0, flip, shrink, reorient, fast;
        logic [4:0] size;
        logic [3:0] base;
        logic [N-1:0] pins;
        always_ff @(posedge clk) begin
            check<=choosing && dut.next==CFG_LANE_WAIT;
            fast<=gen>=3;
            shrink<=state==CFG_LANE_ACCEPT && &active && !dut.loop_eq;
            reorient<=state==CFG_LANE_ACCEPT && chosen==active && reverse!=reversed && !dut.loop_eq;
            pins<=chosen; size<=width; base<=low; flip<=reverse;
        end
        always_comb begin
            if (choosing) begin
                assert(dut.group==chosen);
                if (dut.next==CFG_LANE_WAIT) assert(width!=0);
            end
            if (state==CFG_LANE_ACCEPT) assert((dut.next==CFG_LANE_WAIT)==retry);
            if (check) begin
                assert(state==CFG_LANE_WAIT && active==pins && link_width==size);
                assert(lane_base==base && reversed==flip);
                for (int i=0;i<N;i++)
                    if (pins[i] && !dut.loop_eq)
                        assert(lane_id[8*i+:8]==(flip ? base+size-1-i : i-base));
                cover(size==N);
                if (N>1) begin
                    cover(fast && shrink && size==N/2 && base==N/2 && flip==(!rp && N>2));
                    if (!rp) begin
                        cover(!fast && reorient && size==N && flip);
                        cover(fast && reorient && size==N && !flip);
                    end
                end
            end
        end
    end
endmodule
