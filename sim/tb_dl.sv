// Two data links with a one-cycle channel. Drop credits, corrupt exactly
// one TLP, and make a Completion and Posted request pass a blocked read.
module dl_scenario #(parameter int N=1, G=1, parameter bit BOTH_FEATURES=1)
    (input logic clk, output logic done);
    localparam int TW=1184, W=32, D=N*W;
    logic rst_n, up, inject;
    wire [1:0] dl_active, dl_up, scaled, outstanding, bad_tlp;
    wire [1:0] timeout, proto, overflow, frame_err, recover, fc_err, bad_dllp;
    wire [D-1:0] line[2];
    wire [D/8-1:0] keys[2];
    logic [D-1:0] wire_d[2];
    logic [D/8-1:0] wire_k[2];
    logic [3:0] offset;
    logic head;
    wire [2:0] tx_ready[2], rx_valid[2];
    logic [2:0] tx_valid[2], rx_ready[2];
    logic [TW*3-1:0] tx_packets[2];
    wire [TW*3-1:0] rx_packets[2];
    logic [32:0] sizes[2];
    wire [32:0] lengths[2];
    wire [2:0] rx_cpl_prior[2];
    wire sending_tlp=G<3 ? keys[0][0] && line[0][7:0]==8'hfb : line[0][3:0]==4'hf;
    logic injected;
    int errors, delivered, cpl_seen, np_seen;
    always @(posedge clk) begin
        if (!up) begin offset<=0; injected<=0; end
        else offset<=offset+4'd4;
        head<=offset==0;
        for (int i=0;i<2;i++) begin
            wire_d[i]<=line[i];
            wire_k[i]<=keys[i];
        end
        if (inject && !injected && sending_tlp) begin
            // Flip a sequence bit. This changes the LCRC, not the frame CRC.
            wire_d[0][18]<=~line[0][18];
            injected<=1;
        end
        if (|bad_tlp) errors++;
        if (up && |(timeout|proto|overflow|frame_err|recover|fc_err|bad_dllp))
            $fatal(1,"%m link error %b",{timeout,proto,overflow,frame_err,recover,fc_err,bad_dllp});
        if (rx_ready[1][0] && rx_valid[1][0]) begin
            if (rx_packets[1][127:96]!==delivered || lengths[1][10:0]!=4)
                $fatal(1,"%m P out of order: got %h expected %0d",rx_packets[1][127:96],delivered);
            delivered++;
        end
        if (rx_ready[1][1] && rx_valid[1][1]) np_seen++;
        if (rx_ready[1][2] && rx_valid[1][2]) begin
            if (!cpl_seen && rx_cpl_prior[1]!==4) $fatal(1,"%m missing Posted dependency");
            cpl_seen++;
        end
    end
    for (genvar p=0;p<2;p++) begin : partner
        pcie_dl #(.LANES(N),.PIPE_WIDTH(W),.RX_DEPTH(4),.CPL_DEPTH(4),.RETRY_DEPTH(8)) dut(
            .clk,.rst_n,.link_up(up),.in_l0(up),.tx_hold(1'b0),.capture_data(up),.gen(3'(G)),
            .link_width(5'(N)),.pclk_rate(G<3 ? 5'd0 : 5'd4),.symbol_step(up),.tx_take(up),
            .pause_req(1'b0),.block_offset(offset),.tx_data(line[p]),.tx_k(keys[p]),
            .rx_valid(up),.block_start(head),.os_boundary(1'b0),.rx_error(1'b0),
            .rx_data(wire_d[1-p]),.rx_k(wire_k[1-p]),
            .link_disable(1'b0),.feature_enable(BOTH_FEATURES || p==0),.extended_sync(1'b0),.mps(3'd0),
            .dl_up(dl_up[p]),.dl_active(dl_active[p]),.scaled(scaled[p]),
            .tx_valid(tx_valid[p]),.tx_tlp(tx_packets[p]),.tx_dwords(sizes[p]),.tx_ready(tx_ready[p]),
            .rx_tlp_valid(rx_valid[p]),.rx_tlp(rx_packets[p]),.rx_dwords(lengths[p]),.rx_ready(rx_ready[p]),.rx_cpl_prior(rx_cpl_prior[p]),
            .aspm_reject(1'b0),.pm_valid(1'b0),.block_tlp(1'b0),.ack_only(1'b0),.pm_type(8'b0),
            .recovery_req(recover[p]),.outstanding(outstanding[p]),
            .bad_tlp(bad_tlp[p]),.bad_dllp(bad_dllp[p]),.replay_timeout(timeout[p]),
            .protocol_error(proto[p]),.fc_error(fc_err[p]),.overflow(overflow[p]),.framing_error(frame_err[p]));
    end
    // Put all three classes under load together. Compare each grant
    // with a cyclic scan of traffic which still has enough credits.
    task automatic mixed;
        int turn, winner, issued[3];
        bit [2:0] live, grant;
        turn=1; // The last transfer was Posted.
        for (int i=0;i<3;i++) issued[i]=0;
        tx_packets[0][127:96]=265;
        tx_packets[0][TW+48+:8]=0;
        tx_packets[0][2*TW+96+:32]=0;
        tx_valid[0]=7;
        while (|tx_valid[0]) begin
            @(posedge clk);
            live=tx_valid[0] & partner[0].dut.credit_ok;
            grant=tx_ready[0];
            if (|grant) begin
                winner=turn;
                for (int j=0;j<2;j++) if (!live[winner]) winner=(winner+1)%3;
                if (!live[winner] || grant!==(1<<winner)) $fatal(1,"%m out-of-turn grant");
                turn=(winner+1)%3;
                issued[winner]++;
                @(negedge clk);
                if (issued[winner]==32) tx_valid[0][winner]=0;
                tx_packets[0][127:96]=265+issued[0];
                tx_packets[0][TW+48+:8]=issued[1];
                tx_packets[0][2*TW+96+:32]=issued[2];
            end
        end
        wait(delivered==297 && cpl_seen==33 && np_seen==33 && !(|outstanding));
        @(negedge clk);
    endtask
    task automatic send(input int cls, input int value);
        case (cls)
            0: tx_packets[0][0+:TW]={value,96'h00100000_0f563412_01000040};
            1: tx_packets[0][TW+:TW]=96'h00100000_0f563412_01000000;
            2: tx_packets[0][2*TW+:TW]={value,96'h00563412_04000001_0100004a};
        endcase
        sizes[0][11*cls+:11]=cls==1 ? 3 : 4;
        tx_valid[0]=3'b001<<cls;
        do @(posedge clk); while (!tx_ready[0][cls]);
        @(negedge clk);
        tx_valid[0]=0;
    endtask
    initial begin
        up=0; rst_n=0; inject=0; done=0;
        delivered=0; errors=0; cpl_seen=0; np_seen=0;
        for (int p=0;p<2;p++) begin
            tx_valid[p]=0; tx_packets[p]=0; sizes[p]=0; rx_ready[p]=0;
        end
        repeat(3) @(negedge clk);
        rst_n=1; up=1;
        wait (&dl_active);
        @(negedge clk);
        if (dl_up!==3 || scaled!=={2{BOTH_FEATURES}}) $fatal(1,"%m feature negotiation");
        for (int i=0;i<4;i++) send(0,i);
        tx_valid[0]=1;
        repeat (30) begin
            @(posedge clk);
            if (tx_ready[0][0]) $fatal(1,"%m exceeded advertised credits");
        end
        @(negedge clk); tx_valid[0]=0;
        send(1,0); send(2,55);
        rx_ready[1]=3'b100;
        repeat (24) @(negedge clk);
        if (cpl_seen!=1 || rx_valid[1]!==1) $fatal(1,"%m Cpl validation or NP ordering");
        rx_ready[1]=3'b101;
        wait (delivered==4 && cpl_seen==1);
        @(negedge clk);
        inject=1;
        send(0,4);
        wait (delivered==5);
        if (!injected || errors!=1 || np_seen!=0) $fatal(1,"%m retry or bypass");
        @(negedge clk);
        rx_ready[1]=7;
        wait (np_seen==1);
        @(negedge clk);
        for (int i=5;i<265;i++) send(0,i);
        wait (delivered==265 && !(|outstanding));
        if (errors!=1 || cpl_seen!=1 || np_seen!=1) $fatal(1,"%m delivery count");
        @(negedge clk);
        mixed();
        up=0;
        repeat (3) @(negedge clk);
        if (|dl_active || |rx_valid[1]) $fatal(1,"%m down");
        done=1;
    end
endmodule

module tb_dl;
    bit clk;
    always #5 clk=!clk;
    wire [1:0] done;
    dl_scenario #(1,1,0) legacy(clk,done[0]);
    dl_scenario #(8,5,1) block_mode(clk,done[1]);
    initial begin
        wait (&done);
        $display("PASS DL: 96 mixed transfers, features, VC0 credits, backpressure, ordering, LCRC fault, NAK and replay");
        $finish;
    end
    initial #200000 $fatal(1,"DL timeout; active=%b/%b delivered=%0d/%0d",legacy.dl_active,
                           block_mode.dl_active,legacy.delivered,block_mode.delivered);
endmodule
