// A Retimer may return broadcast results before the local PHY has
// committed its final Stop counts. Base 5.0 sections 4.2.13.2-3.
module tb_margin_broadcast #(parameter int NEXT=0);
    bit clk, rst_n, rx_valid, recovery, align_blocks;
    bit [2:0] gen=NEXT==9 ? 4 : 5;
    bit rate_ready=1, link_down;
    bit [15:0] control=16'h9c38;
    bit [14:0] rx_cmd;
    bit [7:0] p2m;
    wire [7:0] m2p;
    wire [15:0] status;
    wire [14:0] tx_cmd;
    wire [11:0] phy_control;
    wire [1:0] phy_status;
    wire [6:0] samples;
    wire [5:0] errors;
    wire clear_done, margin_idle;
    always #1 clk=!clk;
    bit final_zero;
    always @(posedge clk)
        if ((NEXT==14 || NEXT==15) && clear_done && !final_zero)
            $fatal(1,"Clear completed before the post-ACK zero");
    pcie_margin #(.ROOT_PORT(1)) lane(
        .clk,.rst_n,.tick_us(1'b0),.dl_active(rst_n && !link_down),.in_l0(!recovery),.in_recovery(recovery),
        .retimer(1'b1),.gen,.control,.status,.rx_valid,.rx_cmd,.tx_cmd,
        .phy_control,.phy_status,.samples,.errors,.clear_done,.margin_idle);
    pcie_pipe_bus bus(.clk,.rst_n,.phy_status(1'b0),.gen,.pclk_rate(5'd4),
        .tx_eq_phase(1'b0),
        .rate_ready,.p2m,.m2p,.polarity(1'b0),.align_blocks,.eval_req(1'b0),
        .eval_reject(1'b0),.eval_phase(1'b0),.deemph(18'd1),.peer_limits(12'd0),.tx_margin(3'd0),
        .margin_control(phy_control),.margin_status(phy_status),.samples,.errors,
        .clear_done,.margin_idle,.elastic_reset(1'b0));

    task automatic drive(input logic [7:0] b);
        p2m=b; @(negedge clk); p2m=0;
    endtask
    task automatic report(input logic [7:0] count, err, input bit completion);
        drive(8'h10); drive(1); drive(count);
        drive(completion ? 8'h10 : 8'h20); drive(2); drive(err);
        if (completion) begin drive(8'h20); drive(0); drive(1); end
        if (m2p!==8'h50) $fatal(1,"missing PHY report Ack");
        @(negedge clk);
    endtask
    task automatic request(input logic [23:0] expected);
        while (!m2p) @(negedge clk);
        for (int i=2;i>=0;i--) begin
            if (m2p!==expected[8*i+:8]) $fatal(1,"unexpected PIPE byte %h",m2p);
            @(negedge clk);
        end
    endtask
    // One Retimer (Rx B). Read the response after 10 us at 1 GHz.
    task automatic broadcast_cmd(input logic [15:0] cmd, reply);
        control=cmd;
        repeat(10000) @(negedge clk);
        if (tx_cmd!=={cmd[15:8],cmd[6:0]}) $fatal(1,"downstream command");
        rx_valid=1; rx_cmd={reply[15:8],reply[6:0]};
        @(negedge clk); rx_valid=0;
        if (status!==reply) $fatal(1,"broadcast %h returned %h",cmd,status);
    endtask
    task automatic measure;
        control=16'h0219;
        request(24'h100182); request(24'h20000f); drive(8'h50); report(0,0,1);
        repeat(10000) @(negedge clk);
        report(84,2,0); @(negedge clk);
        if (status!==16'h8219) $fatal(1,"local measurement");
        broadcast_cmd(16'h9c38,16'h9c38);
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        broadcast_cmd(16'h9c38,16'h9c38);
        if (NEXT==10 || NEXT==12 || NEXT==13) begin
            // No active measurement. Cancel a queued Clear but drain
            // one already committed, even if its ACK arrives after DL_Down.
            if (NEXT!=10) begin
                recovery=1; align_blocks=1; request(24'h200801); drive(8'h50);
                align_blocks=0; request(24'h200800); recovery=0;
                broadcast_cmd(16'h5510,16'h5512);
            end else fork
                broadcast_cmd(16'h5510,16'h5512);
                request(24'h200004);
            join
            broadcast_cmd(16'h9c38,16'h9c38);
            // Release the outstanding alignment write immediately before
            // DL_Down. The old Clear would win arbitration on this edge.
            if (NEXT==13) drive(8'h50);
            link_down=1; repeat(5) begin
                @(negedge clk);
                if (NEXT==13 && m2p) $fatal(1,"Clear dispatched on DL_Down");
            end
            link_down=0;
            if (NEXT==10) begin
                if (margin_idle) $fatal(1,"old Clear lost before its ACK");
                broadcast_cmd(16'h5510,16'h5512);
                drive(8'h50);
                if (margin_idle) $fatal(1,"old Clear lost before its report");
                report(33,0,0);
                request(24'h200004); drive(8'h50); report(34,0,0);
            end else begin
                if (NEXT==12) drive(8'h50);
                repeat(12) begin
                    @(negedge clk);
                    if (m2p) $fatal(1,"old Clear replayed across DL_Down");
                end
            end
            broadcast_cmd(16'h9c38,16'h9c38);
            measure();
            $display("PASS idle Clear across DL_Down NEXT=%0d",NEXT);
            $finish;
        end
        if (NEXT==11 || NEXT==17) begin
            // The committed Start still awaits ACK. Stop has to wait
            // for its posted result before clearing the final count.
            control=16'h0219;
            request(24'h100182); request(24'h20000f);
            repeat(10000) @(negedge clk);
            if (status!==16'h4019) $fatal(1,"missing setup");
            broadcast_cmd(16'h9c38,16'h9c38);
            broadcast_cmd(16'h5510,16'h5512);
            broadcast_cmd(16'h9c38,16'h9c38);
            broadcast_cmd(16'h0f10,16'h0f12);
            if (NEXT==11) broadcast_cmd(16'h9c38,16'h9c38);
            drive(8'h50); report(0,0,1);
            request(24'h100100); request(24'h200000); drive(8'h50); report(45,2,1);
            request(24'h200004); drive(8'h50); report(45,0,0);
            if (NEXT==17) broadcast_cmd(16'h9c38,16'h9c38);
            measure();
            $display("PASS Start ACK after Clear and Stop, restart");
            $finish;
        end
        if (NEXT!=18) measure();
        if (NEXT==16 || (NEXT>=18 && NEXT<=20)) begin
            // Software sees the Retimer reply before the local reset report.
            bit [23:0] reset_write;
            reset_write=NEXT==18 ? 24'h200004 : 24'h200007;
            if (NEXT==20) begin
                control=16'h5511;
                request(reset_write); drive(8'h50); report(85,0,0);
                repeat(10000) @(negedge clk);
                if (status!==16'h5511) $fatal(1,"first local Clear");
            end else fork
                broadcast_cmd(16'h5510,16'h5512);
                begin request(reset_write); drive(8'h50); end
            join
            broadcast_cmd(16'h9c38,16'h9c38);
            if (NEXT==20) control=16'h5511;
            else if (NEXT==18) fork
                // The old reset completes on the new command's first edge.
                begin while (!clear_done) @(negedge clk); control=16'h5511; end
                report(85,0,0);
            join
            else begin
                if (NEXT==19) begin
                    broadcast_cmd(16'h5510,16'h5512);
                    broadcast_cmd(16'h9c38,16'h9c38);
                end else begin
                    control=16'h5511;
                    repeat(10000) @(negedge clk);
                end
                report(85,0,0);
            end
            @(negedge clk);
            if (status!==16'h9c38) $fatal(1,"first report paid for second Clear");
            request(reset_write); drive(8'h50);
            repeat(10000) begin
                @(negedge clk);
                if (status!==16'h9c38 || m2p) $fatal(1,"Clear before its report");
            end
            report(86,0,0);
            repeat(10000) begin
                @(negedge clk);
                if (m2p) $fatal(1,"held Clear repeated");
            end
            if (status!==(NEXT==19 ? 16'h9c38 : 16'h5511) ||
                samples!=86 || phy_control[0]!=(NEXT!=18)) $fatal(1,"second Clear");
            $display("PASS two Clears with independent reports NEXT=%0d",NEXT);
            $finish;
        end
        if (NEXT==21) begin
            // Both commands precede the only reset of the final Stop count.
            fork
                broadcast_cmd(16'h0f10,16'h0f12);
                begin request(24'h100100); request(24'h200000); drive(8'h50); end
            join
            broadcast_cmd(16'h9c38,16'h9c38);
            repeat(2) begin
                broadcast_cmd(16'h5510,16'h5512);
                broadcast_cmd(16'h9c38,16'h9c38);
            end
            broadcast_cmd(16'h0f10,16'h0f12);
            report(45,2,1);
            request(24'h200004); drive(8'h50); report(45,0,0);
            repeat(10000) begin
                @(negedge clk);
                if (m2p || errors || !margin_idle) $fatal(1,"queued Clear after Stop");
            end
            $display("PASS queued Clears during Stop complete under held Normal");
            $finish;
        end
        if (NEXT==14 || NEXT==15) begin
            fork
                broadcast_cmd(16'h5510,16'h5512);
                begin
                    request(24'h200007);
                    report(85,0,0); // unsolicited, before the PHY write ACK
                end
            join
            broadcast_cmd(16'h9c38,16'h9c38);
            recovery=1;
            if (NEXT==14) begin rate_ready=0; gen=4; end
            else link_down=1;
            repeat(4) @(negedge clk);
            drive(8'h50); rate_ready=1;
            // A late periodic update still carries a nonzero error count.
            report(86,2,0);
            repeat(12000) begin
                @(negedge clk);
                if (m2p || clear_done || margin_idle) $fatal(1,"Stop overtook Clear report");
            end
            final_zero=1; report(87,0,0);
            request(24'h100100); request(24'h200000); drive(8'h50); report(88,0,1);
            recovery=0; link_down=0;
            broadcast_cmd(16'h9c38,16'h9c38);
            measure();
            $display("PASS active Clear completed after abort, restart Gen%0d NEXT=%0d",gen,NEXT);
            $finish;
        end
        if (NEXT>=5) begin
            // Same-rate Recovery keeps the running step. The PHY applied
            // BlockAlignControl at SDS but has not yet sent the Write Ack.
            recovery=1; align_blocks=1;
            request(24'h200801); drive(8'h50);
            repeat(10000) @(negedge clk);
            align_blocks=0; request(24'h200800);
            recovery=0;
            broadcast_cmd(16'h5510,16'h5512);
            broadcast_cmd(16'h9c38,16'h9c38);
            if (NEXT>=6 && NEXT<=8) begin
                // A rate change ends the old measurement, even when
                // software already ended it through a Retimer broadcast.
                broadcast_cmd(16'h0f10,16'h0f12);
                broadcast_cmd(16'h9c38,16'h9c38);
                recovery=1;
                if (NEXT==8) link_down=1;
                else begin rate_ready=0; gen=NEXT==6 ? 3 : 4; end
                repeat(4) @(negedge clk);
                drive(8'h50); rate_ready=1;
                request(24'h100100); request(24'h200000); drive(8'h50); report(87,2,1);
                recovery=0; link_down=0; repeat(10000) @(negedge clk);
                if (NEXT==6) begin
                    recovery=1; rate_ready=0; gen=4; repeat(12) @(negedge clk);
                    rate_ready=1; recovery=0;
                end
                broadcast_cmd(16'h9c38,16'h9c38);
                measure();
                $display("PASS queued Clear cancelled, restart Gen%0d NEXT=%0d",gen,NEXT);
                $finish;
            end
            fork
                broadcast_cmd(16'h0f10,16'h0f12);
                begin
                    repeat(NEXT==9 ? 7500 : 5000) @(negedge clk);
                    if (phy_control!==12'h827) $fatal(1,"Clear lost Start or offset");
                    drive(8'h50);
                    request(24'h200007); drive(8'h50); report(86,0,0);
                    request(24'h100100); request(24'h200000); drive(8'h50); report(87,1,1);
                end
            join
            broadcast_cmd(16'h9c38,16'h9c38);
            if (!margin_idle || errors!=1 || samples!=87) $fatal(1,"lost final Stop report");
            fork
                broadcast_cmd(16'h5510,16'h5512);
                begin request(24'h200004); drive(8'h50); report(87,0,0); end
            join
            broadcast_cmd(16'h9c38,16'h9c38);
            measure();
            $display("PASS Gen%0d delayed 008h ACK, Clear before Stop, restart",gen);
            $finish;
        end
        fork
            broadcast_cmd(16'h0f10,16'h0f12);
            begin
                request(24'h100100); request(24'h200000); drive(8'h50);
            end
        join
        broadcast_cmd(16'h9c38,16'h9c38);
        broadcast_cmd(16'h5510,16'h5512);
        broadcast_cmd(16'h9c38,16'h9c38);
        // A valid step may be cancelled in setup. An out-of-range step
        // is rejected locally. Neither reaches the PHY to reset errors.
        if (NEXT==1 || NEXT==2) begin
            control=NEXT==1 ? 16'h4219 : 16'h2119;
            repeat(10000) @(negedge clk);
            if (status!==(NEXT==1 ? 16'h4019 : 16'hc019)) $fatal(1,"step status %h",status);
            broadcast_cmd(16'h9c38,16'h9c38);
            if (NEXT==1) begin
                broadcast_cmd(16'h0f10,16'h0f12);
                broadcast_cmd(16'h9c38,16'h9c38);
            end
        end else if (NEXT==4) begin
            // Keep the next valid step pending. It must start only
            // after the older Clear has completed on PIPE.
            control=16'h0219; repeat(10000) @(negedge clk);
            if (status!==16'h4019) $fatal(1,"deferred step status %h",status);
        end
        recovery=NEXT==3;
        report(86,3,1);
        if (recovery) begin
            repeat(10000) begin
                @(negedge clk);
                if (m2p) $fatal(1,"Clear issued in Recovery");
            end
            recovery=0;
        end
        request(24'h200004); drive(8'h50); report(86,0,0);
        if (NEXT!=4) repeat(12) begin
            @(negedge clk);
            if (m2p || !margin_idle || errors || samples!=86 || status!==16'h9c38)
                $fatal(1,"clear disturbed final counts or broadcast response");
        end

        // A completed Clear still in the register must not clear errors
        // gathered later when a threshold crossing forces a new Stop.
        measure();
        fork
            broadcast_cmd(16'h5510,16'h5512);
            begin
                request(24'h200007); drive(8'h50); report(85,0,0);
                report(86,5,0);
                request(24'h100100); request(24'h200000); drive(8'h50); report(87,6,1);
                repeat(12) begin
                    @(negedge clk);
                    if (m2p || errors!=6) $fatal(1,"broadcast Clear executed twice");
                end
            end
        join
        broadcast_cmd(16'h9c38,16'h9c38);
        control=16'h0219; repeat(10000) @(negedge clk);
        if (status!==16'h0619) $fatal(1,"lost errors after Clear");
        $display("PASS broadcast Clear survives delayed local Stop and executes once, NEXT=%0d",NEXT);
        $finish;
    end
    initial #2200000 $fatal(1,"missing local PIPE request, control=%h errors=%d",control,errors);
endmodule
