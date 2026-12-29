// Exercise both directions of the VC0 credit counter at its real width.
// The peer echoes each grant. The expected values are counts of actual
// buffers freed, independent of the representation used by the RTL.
module fc_window #(
    parameter int DEPTH=8, PAYLOAD=4096, H_SCALE=1, D_SCALE=2
) (input logic clk, output logic done);
    import pcie_dl_pkg::*;
    localparam int UNIT=PAYLOAD/16;
    bit rst_n, link_up, grant, dllp_valid, old_post, posted_full;
    bit [31:0] dllp;
    bit [2:0] consume, released;
    bit [26:0] costs, returned;
    wire [2:0] credit_ok;
    wire valid, dl_up, dl_active, scaled, fc_error;
    wire [31:0] packet;
    pcie_flow #(.MAX_PAYLOAD(PAYLOAD),.RX_DEPTH(DEPTH)) flow(
        .clk,.rst_n,.link_up,.in_l0(link_up),.tx_enabled(link_up),.link_disable(1'b0),.feature_enable(1'b1),.old_post,.posted_full,.extended_sync(1'b0),
        .pclk_rate(5'd4),.mps(3'($clog2(UNIT/8))),.dllp_valid,.dllp,.received_tlp(1'b0),
        .consume,.released,.costs,.returned,.grant,.credit_ok,.valid,.dl_up,.dl_active,
        .scaled,.fc_error,.packet);

    function automatic int quantum(input int code);
        return code==3 ? 16 : code==2 ? 4 : 1;
    endfunction
    task automatic verify(input int phase, pool, headers, data, hs, ds);
        int h, d;
        h=(headers/quantum(hs))%256;
        d=(data/quantum(ds))%4096;
        if (!valid || packet[7:0]!==((phase<<6)|(pool<<4)) ||
            packet[15:14]!==hs[1:0] || packet[21:20]!==ds[1:0] ||
            {packet[13:8],packet[23:22]}!==h[7:0] || {packet[19:16],packet[31:24]}!==d[11:0])
            $fatal(1,"%m observed %h for class %0d phase %0d, expected %0d/%0d scales %0d/%0d",
                   packet,pool,phase,h,d,hs,ds);
    endtask
    task automatic echo_init(input bit clear_scales);
        dllp=packet;
        if (clear_scales) begin dllp[15:14]=0; dllp[21:20]=0; end
        @(negedge clk);
    endtask
    // Repeat a warm start with the final old packet released in
    // FC_INIT1, FC_INIT2 or DL_Active. Echo the advertised credits.
    task automatic resume(input int negotiated, drain);
        int scale, cap_h, cap_d;
        cap_h=DEPTH<127 ? DEPTH : 127;
        cap_d=DEPTH*UNIT<2047 ? DEPTH*UNIT : 2047;
        scale=negotiated!=0;
        link_up=0; grant=0; dllp_valid=0; released=0; consume=0;
        old_post=1; posted_full=1;
        @(negedge clk); link_up=1;
        @(negedge clk);
        if (!valid || packet!==32'h01000002) $fatal(1,"blocked feature exchange");
        dllp_valid=1; dllp=negotiated ? 32'h01008002 : 32'h00000040;
        grant=1; @(negedge clk); grant=0; dllp_valid=0;
        if (valid) $fatal(1,"advertised full buffer");
        // Free one spare slot while older traffic is still queued.
        released=1; returned=1; @(negedge clk); released=0; posted_full=0;
        grant=1; dllp_valid=1; #1;
        verify(1,0,1,UNIT,scale,scale); echo_init(negotiated==2);
        released=drain==1; echo_init(negotiated==2);
        if (released) old_post=0;
        released=0; echo_init(negotiated==2);
        if (!dl_up || dl_active) $fatal(1,"warm FC_INIT2");
        verify(3,0,old_post ? 1 : cap_h,old_post ? UNIT : cap_d,scale,scale);
        echo_init(negotiated==2);
        released=drain==2; echo_init(negotiated==2);
        if (released) old_post=0;
        released=0; echo_init(negotiated==2);
        if (!dl_active) $fatal(1,"blocked warm restart");
        dllp_valid=0; grant=0;
        if (drain==3) begin
            costs=UNIT; consume=1; released=1; #1;
            if (!credit_ok[0]) $fatal(1,"missing spare slot");
            @(negedge clk); consume=0; released=0;
            if (credit_ok[0]) $fatal(1,"reused old credit");
            verify(2,0,1,UNIT,negotiated==1,negotiated==1);
            grant=1; released=1;
            @(negedge clk); old_post=0; released=0; #1;
        end
        scale=negotiated==1;
        verify(2,0,cap_h,cap_d,scale,scale);
        grant=1; dllp_valid=1; dllp=packet; released=1; returned=UNIT;
        @(negedge clk); released=0;
        verify(2,0,cap_h+1,cap_d+UNIT,scale,scale);
        if (fc_error) $fatal(1,"changed scale during warm restart");
    endtask
    initial begin
        int h,d,hs,ds,window,cost;
        done=0; repeat(2) @(negedge clk); rst_n=1;
        for (int negotiated=2;negotiated>=0;negotiated--) begin
            link_up=0; dllp_valid=0; grant=0; consume=0; released=0;
            @(negedge clk); link_up=1; @(negedge clk);
            if (packet!==32'h01000002) $fatal(1,"discovery");
            dllp_valid=1; dllp=negotiated ? 32'h01008002 : 32'h00000040;
            grant=1; @(negedge clk);
            h=negotiated ? 2032 : 127; if (h>DEPTH) h=DEPTH;
            d=negotiated ? 32752 : 2047; if (d>DEPTH*UNIT) d=DEPTH*UNIT;
            hs=negotiated ? H_SCALE : 0; ds=negotiated ? D_SCALE : 0;
            if (scaled!==(negotiated!=0)) $fatal(1,"negotiation");
            for (int phase=1;phase<=3;phase+=2) begin
                verify(phase,0,h,d,hs,ds); echo_init(negotiated==2);
                verify(phase,1,h,negotiated || DEPTH<=2047 ? DEPTH : 2047,
                       hs,negotiated ? (DEPTH>2047 ? 2 : 1) : 0);
                echo_init(negotiated==2);
                verify(phase,2,0,0,negotiated!=0,negotiated!=0);
                echo_init(negotiated==2);
            end
            if (negotiated==2) begin
                if (scaled) $fatal(1,"zero InitFC scales on VC0");
                h/=quantum(hs); d/=quantum(ds); hs=0; ds=0;
            end
            grant=0; dllp_valid=0; costs=UNIT; consume=1;
            if (!dl_active) $fatal(1,"FC not active");
            window=h<d/UNIT ? h : d/UNIT;
            repeat(window) begin
                #1; if (!credit_ok[0]) $fatal(1,"premature stall");
                @(negedge clk);
            end
            if (credit_ok[0]) $fatal(1,"overcommit");
            consume=0; returned=UNIT; released=1;
            repeat(window) @(negedge clk);
            released=0; h+=window; d+=window*UNIT;
            verify(2,0,h,d,hs,ds);
            grant=1; dllp_valid=1; dllp=packet; @(negedge clk);
            // Mix small and maximum writes across header and data wraps.
            for (int n=0;n<4100;n++) begin
                cost=n%3 ? 1 : UNIT;
                costs=cost; returned=cost; consume=1; released=1;
                #1;
                if (!credit_ok[0] || fc_error) $fatal(1,"%m wrap %0d stalled",n);
                @(negedge clk);
                h++; d+=cost;
                verify(2,0,h,d,hs,ds); dllp=packet;
            end
        end
        for (int n=0;n<3;n++)
            for (int when_empty=1;when_empty<=3;when_empty++) resume(n,when_empty);
        done=1;
    end
endmodule

module tb_fc_window;
    bit clk;
    always #5 clk=!clk;
    wire [4:0] done;
    fc_window #(8,4096,1,2) a(clk,done[0]);
    fc_window #(64,4096,1,3) b(clk,done[1]);
    fc_window #(128,128,2,1) c(clk,done[2]);
    fc_window #(512,4096,3,3) d(clk,done[3]);
    fc_window #(2048,128,3,3) e(clk,done[4]);
    initial begin
        wait(&done);
        $display("PASS FC windows: local and remote scale 1/4/16, 4 KiB payload, ceiling, fallback, wrap, refill and retained Posted traffic");
        $finish;
    end
    initial #300000 $fatal(1,"credit window timeout");
endmodule
