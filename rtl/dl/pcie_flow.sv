// VC0. Both ends choose independent scales for each of six credit pools.
// Base 5.0 sections 2.6 and 3.4.
module pcie_flow #(
    parameter int MAX_PAYLOAD=128, RX_DEPTH=8, ND=1
) (
    input  logic clk, rst_n, link_up, link_disable, in_l0, tx_enabled, feature_enable, extended_sync,
    input  logic [4:0] pclk_rate,
    input  logic [2:0] mps,
    input  logic [ND-1:0] dllp_valid,
    input  logic [32*ND-1:0] dllp,
    input  logic received_tlp, old_post, posted_full,
    input  logic [2:0] consume, released,
    input  logic [26:0] costs, returned,
    input  logic grant,
    output logic [2:0] credit_ok,
    output logic valid, both_due, dllp_enabled, dl_up, dl_active, scaled, feature_valid, fc_error, fc_timeout, have_fc,
    output logic [22:0] remote_features,
    output logic [31:0] packet
);
    import pcie_dl_pkg::*;
    function automatic logic [1:0] scale_for(input int count, limit);
        return count<=limit ? 1 : count<=limit*4 ? 2 : 3;
    endfunction
    localparam logic [2:0] DOWN=0, DISCOVER=1, FIRST=2, SECOND=3, ACTIVE=4;
    logic [2:0] state, seen, init, update;
    logic [1:0] cls;
    logic [1:0] due;
    logic sent_set, fi2, feature_rx, finish_feature, saw_second;
    logic [22:0] features;
    logic [31:0] advert[0:2];
    logic [1:0] hs[0:2], ds[0:2];
    logic [18:0] timer;
    wire [18:0] period=(extended_sync ? 19'd7500 : 19'd1875)<<pclk_rate;
    wire refresh=tx_enabled && timer>=period-1'b1;
    wire set_sent=sent_set || (grant && cls==COMPLETION);
    assign dllp_enabled=link_up && state!=DOWN;
    assign dl_active=state==ACTIVE && link_up;
    assign dl_up=(state==SECOND || state==ACTIVE) && link_up;
    wire link_scaled=feature_valid && remote_features[0];
    wire [2:0] peer_scaled;
    // InitFC advertises link support. UpdateFC additionally requires
    // that VC0 actually received nonzero scale fields (Table 3-4).
    assign scaled=link_scaled && (!dl_active || &peer_scaled);
    wire negotiate=feature_valid ? remote_features[0] :
                   state==DISCOVER && feature_rx && features[0];

    wire [ND-1:0] feature, leave_feature, subsequent, is_fc2, is_update;
    wire [ND-1:0] initial_fc[0:2], update_fc[0:2], mismatch[0:2];
    wire [2:0] scale_fault;
    // At each slot only earlier DLLPs can have ended discovery or
    // completed FI1. Keep the limits in the slot that completes FI1.
    for (genvar j=0;j<ND;j++) begin : slot
        localparam logic [ND-1:0] EARLIER=ND'((1<<j)-1);
        wire [31:0] p=dllp[32*j+:32];
        wire fc=dllp_valid[j] && p[3:0]==0 && p[5:4]!=3;
        wire is_fc1=fc && p[7:6]==FC1;
        assign is_fc2[j]=fc && p[7:6]==FC2;
        assign is_update[j]=fc && p[7:6]==UPDATE;
        wire found=dllp_valid[j] && p[7:0]==FEATURE;
        assign leave_feature[j]=is_fc1 || (dllp_valid[j] && p[7:0]==1) || (found && p[15]);
        assign feature[j]=found && !(|(leave_feature & EARLIER));
        wire first=state==FIRST || state==DISCOVER && |leave_feature[j:0];
        wire [2:0] prior;
        for (genvar c=0;c<3;c++) begin : by_class
            assign initial_fc[c][j]=first && (is_fc1 || is_fc2[j]) && p[5:4]==2'(c);
            assign prior[c]=seen[c] || |(initial_fc[c] & EARLIER);
            // Check the negotiated link even when VC0 recorded zero scales (2.6.1).
            assign mismatch[c][j]=link_scaled && (hs[c]!=p[15:14] || ds[c]!=p[21:20]);
            assign update_fc[c][j]=dl_up && is_update[j] && p[5:4]==2'(c);
        end
        assign subsequent[j]=state==SECOND || first && &prior;
    end
    assign finish_feature=|leave_feature;
    assign feature_rx=|feature;
    assign fc_error=|scale_fault;
    assign saw_second=(state==SECOND && received_tlp) || |(subsequent & (is_fc2 | is_update));
    always @* begin
        features=0;
        for (int j=ND-1;j>=0;j--)
            if (feature[j]) features={dllp[32*j+8+:7],dllp[32*j+16+:8],dllp[32*j+24+:8]};
    end
    for (genvar c=0;c<3;c++) begin : received
        wire [ND-1:0] good=update_fc[c] & ~mismatch[c];
        wire [ND-1:0] capture=initial_fc[c] & ~subsequent;
        wire [ND-1:0] save=capture | good;
        assign init[c]=|capture;
        assign update[c]=|good;
        assign scale_fault[c]=|(update_fc[c] & mismatch[c]);
        always @* begin
            advert[c]=0;
            for (int j=0;j<ND;j++)
                if (save[j]) advert[c]=dllp[32*j+:32];
        end
    end

    // With retained RP traffic, advertise one spare slot. Keep unity
    // scales for this link. Restore the window when the last old packet
    // retires. Its cost belongs to the previous link.
    logic restart;
    wire reduced=restart || (state==FIRST && old_post);
    wire [1:0] phase=state==FIRST ? FC1 : state==SECOND ? FC2 : UPDATE;
    wire [31:0] local_advert[0:2];
    wire [11:0] local_h[0:2];
    wire [15:0] local_d[0:2];
    // Base 5.0 section 2.6.1.2 permits any valid DLLP to restart
    // the receive timer. 240 us lies inside the 200 to 300 us window.
    wire [2:0] max_ok, finite_credit;
    logic [19:0] quiet;
    wire [19:0] timeout_limit=20'd15000 << pclk_rate;
    // Count in L0 once DLLPs are enabled, even if transmission is held.
    wire watching=dllp_enabled && in_l0 && |finite_credit && !(|dllp_valid);
    assign fc_timeout=watching && quiet==timeout_limit-1'b1;
    always_ff @(posedge clk)
        if (!rst_n || !watching || fc_timeout) quiet<=0;
        else quiet<=quiet+1'b1;

    assign have_fc=dl_active && &max_ok;
    for (genvar i=0;i<3;i++) begin : pool
        // Accumulate in single credit units, including any fraction
        // of the next advertised quantum. Zero means infinite at InitFC.
        localparam int H=i==COMPLETION ? 0 : RX_DEPTH;
        localparam int D=i==POSTED ? RX_DEPTH*(MAX_PAYLOAD/16) : H;
        localparam logic [1:0] HS=scale_for(H,127), DS=scale_for(D,2047);
        localparam int H_MAX=H>2032 ? 2032 : H, D_MAX=D>32752 ? 32752 : D;
        logic [11:0] freed_h;
        logic [15:0] freed_d;
        assign peer_scaled[i]=hs[i]!=0 && ds[i]!=0;
        // A partner that sent zero scales counts from the raw InitFC
        // fields. Preserve that starting count when sending UpdateFC.
        wire [11:0] base_h=12'(scaled ? H_MAX : link_scaled ? H_MAX>>scale_shift(HS) : H>127 ? 127 : H);
        wire [15:0] base_d=16'(scaled ? D_MAX : link_scaled ? D_MAX>>scale_shift(DS) : D>2047 ? 2047 : D);
        wire retained=i==POSTED && reduced;
        wire single_slot=old_post || state==FIRST;
        wire [11:0] restart_h=single_slot ? 12'd1 : 12'(H>127 ? 127 : H);
        wire [15:0] restart_d=single_slot ? 16'(MAX_PAYLOAD/16) : 16'(D>2047 ? 2047 : D);
        assign local_h[i]=(retained ? restart_h : base_h)+freed_h;
        assign local_d[i]=(retained ? restart_d : base_d)+freed_d;
        assign local_advert[i]=fc_packet(phase,2'(i),local_h[i],local_d[i],
            scaled ? (retained ? 2'd1 : HS) : 2'd0,scaled ? (retained ? 2'd1 : DS) : 2'd0);
        always_ff @(posedge clk) begin
            if (!rst_n || !dl_up) begin
                freed_h<=0;
                freed_d<=0;
            end else if (released[i] && i!=COMPLETION && !(i==POSTED && old_post)) begin
                freed_h<=freed_h+1'b1;
                freed_d<=freed_d+16'(returned[9*i+:9]);
            end
        end
        wire [31:0] p=advert[i];
        wire [7:0] h={p[13:8],p[23:22]};
        wire [11:0] d={p[19:16],p[31:24]};
        logic [11:0] h_limit, h_used;
        logic [15:0] d_limit, d_used;
        logic inf_h, inf_d;
        assign finite_credit[i]=!(inf_h && inf_d);
        wire [2:0] h_shift=scale_shift(hs[i]), d_shift=scale_shift(ds[i]);
        wire [11:0] h_half=12'd128<<h_shift;
        wire [15:0] d_half=16'd2048<<d_shift;
        wire [11:0] h_delta=(h_limit-h_used-1'b1) & ((h_half<<1)-1'b1);
        wire [15:0] d_delta=(d_limit-d_used-16'(costs[9*i+:9])) & ((d_half<<1)-1'b1);
        wire [15:0] required=i==NONPOSTED ? 16'd1 : 16'd8<<mps;
        wire [15:0] d_max=(d_limit-d_used-required) & ((d_half<<1)-1'b1);
        assign max_ok[i]=(inf_h || h_delta<=h_half) && (inf_d || d_max<=d_half);
        assign credit_ok[i]=dl_active && (inf_h || h_delta<=h_half) && (inf_d || d_delta<=d_half);
        wire [1:0] received_hs=negotiate ? p[15:14] : 2'b0;
        wire [1:0] received_ds=negotiate ? p[21:20] : 2'b0;
        always_ff @(posedge clk) begin
            if (!rst_n || !link_up) begin
                hs[i]<=0; ds[i]<=0; inf_h<=0; inf_d<=0;
                h_limit<=0; d_limit<=0; h_used<=0; d_used<=0;
            end else begin
                if (init[i]) begin
                    hs[i]<=received_hs; ds[i]<=received_ds;
                    inf_h<=h==0; inf_d<=d==0;
                    h_limit<=12'(h)<<scale_shift(received_hs);
                    d_limit<=16'(d)<<scale_shift(received_ds);
                end else if (update[i]) begin
                    if (!inf_h) h_limit<=12'(h)<<h_shift;
                    if (!inf_d) d_limit<=16'(d)<<d_shift;
                end
                if (consume[i]) begin
                    h_used<=h_used+1'b1;
                    d_used<=d_used+16'(costs[9*i+:9]);
                end
            end
        end
    end
    wire [1:0] selected=dl_active ? (due[cls[0]] ? cls : {1'b0,~cls[0]}) : cls;
    assign both_due=dl_active && &due;
    assign valid=dllp_enabled && tx_enabled && !(state==FIRST && posted_full) && (!dl_active || |due);
    assign packet=state==DISCOVER ? {8'h01,8'h00,feature_valid,7'd0,FEATURE} :
                  local_advert[selected];

    always_ff @(posedge clk) begin
        if (!rst_n || !link_up) begin
            state<=DOWN; cls<=0; seen<=0; fi2<=0; sent_set<=0; restart<=0;
            feature_valid<=0; remote_features<=0; due<=0; timer<=0;
        end else begin
            if (saw_second) fi2<=1;
            if (state==FIRST && grant && old_post) restart<=1;
            if (state==DISCOVER || state==FIRST) seen<=seen | init;
            if (state==DISCOVER && feature_rx && !feature_valid) begin
                feature_valid<=1;
                remote_features<=features;
            end
            if (state==FIRST || state==SECOND) begin
                if (grant) begin
                    cls<=cls==COMPLETION ? POSTED : cls+1'b1;
                    if (cls==COMPLETION) sent_set<=1;
                end
            end
            case (state)
                // Link Disable only gates departure from DL_Inactive (3.2.1).
                DOWN: if (!link_disable) state<=feature_enable ? DISCOVER : FIRST;
                DISCOVER: if (finish_feature) state<=FIRST;
                FIRST: if (&(seen | init) && set_sent) begin
                    state<=SECOND; sent_set<=0; cls<=0;
                end
                SECOND: if ((fi2 || saw_second) && set_sent) begin
                    state<=ACTIVE; cls<=0;
                end
                ACTIVE: begin
                    if (tx_enabled) timer<=refresh ? 0 : timer+1'b1;
                    if (grant) begin
                        due[selected[0]]<=0;
                        cls<={1'b0,~selected[0]};
                    end
                end
                default: state<=DOWN;
            endcase
            for (int i=0;i<2;i++)
                if ((dl_up && released[i]) || (dl_active && (refresh || !tx_enabled))) due[i]<=1;
            if (state==SECOND && restart && !old_post) due[0]<=1;
        end
    end
endmodule
