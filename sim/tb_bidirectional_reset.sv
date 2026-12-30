// Both TLs own Tag 0 in opposite directions. Interrupt both split reads
// after the first CplD, while both applications owe the last DW.
module tb_bidirectional_reset #(parameter int MAX_PAYLOAD=128, parameter bit OLD_ABORT=1);
    import pcie_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int EP=0, RP=1, W=8*MAX_PAYLOAD, T=W+160;
    // Leave room for one DW after the MPS boundary without crossing 4 KiB.
    localparam int MPS=MAX_PAYLOAD==4096 ? 2048 : MAX_PAYLOAD;
    localparam int OFFSET=MAX_PAYLOAD==4096 ? 0 : 124, FIRST=(MPS-OFFSET)/4;
    localparam bit [31:0] DEVICE_CTL=($clog2(MAX_PAYLOAD/128)<<12) | ($clog2(MPS/128)<<5);
    bit clk, rst_n, csr_write, cfg, fresh, tail, old_ur;
    always #5 clk=!clk;
    bit [5:0] phase=DET_QUIET;
    bit [11:0] addr;
    bit [31:0] wdata;
    bit [1:0] issue, take, answer;
    wire [1:0] bridge_reset, busy, req_ready, req_error, rsp_valid, last, poisoned;
    wire [1:0] mem_valid, mem_ready, mem_write, mem_io;
    wire [2:0] tx_valid[2], rx_ready[2], status[2];
    wire [3*T-1:0] tx[2];
    wire [32:0] size[2];
    wire [3:0] errors[2], first_be[2], last_be[2];
    wire [15:0] cookie[2], bdf[2];
    wire [10:0] length[2], mem_len[2];
    wire [12:0] bytes[2];
    wire [6:0] lower[2];
    wire [W-1:0] result[2];
    wire [63:0] mem_addr[2], bar[2];
    wire [31:0] csr[2];
    wire [5:0] state=bridge_reset[RP] ? HOT_RESET : phase;
    wire up=state==L0;

    function automatic bit [31:0] base(input bit requester);
        return (requester ? 32'h81234000 : 32'h42001000) + OFFSET;
    endfunction
    function automatic bit [15:0] key(input bit requester, epoch, config_write, input bit [11:0] off);
        return config_write ? {3'b110,epoch,off} : {12'habc,2'b00,epoch,requester};
    endfunction
    function automatic bit [W-1:0] payload(input bit provider, second, epoch);
        payload=0;
        for (int i=0;i<(second ? 1 : FIRST);i++)
            payload[32*i+:32]={8'hbe,provider,epoch,second,5'b10101,i[15:0]};
    endfunction
    for (genvar p=0;p<2;p++) begin : port
        wire [POST_CFG_W-1:0] policy;
        wire [41:0] io_cfg;
        wire [15:0] request_id=key(p,fresh,cfg,addr);
        wire [2:0] operation=cfg ? CFG_WR : MRD;
        wire [W-1:0] data=old_ur ? W'(32'hdeadbeef) : payload(p,tail,fresh);
        pcie_tl #(.ROOT_PORT(p==RP),.LANES(1),.MAX_PAYLOAD(MAX_PAYLOAD)) dut(
            .clk,.rst_n,.tick_us(1'b0),.cpl_tick_us(1'b0),.state,.gen(3'd1),.link_width(5'd1),
            .link_up(up),.dl_up(up),.dl_active(up),.aspm_reject(1'b0),.outstanding(1'b0),
            .tx_precode(1'b0),.feature_valid(1'b0),.remote_features(23'd0),.eq_event(3'd0),
            .eq_status(12'd0),.enhanced_rx(2'd0),.bw_event(2'd0),.gen2_deemphasis(1'b0),
            .retimers(2'd0),.lane_error(1'b0),.parity_error(1'b0),.first_parity_error(1'b0),
            .second_parity_error(1'b0),.trained_presets(15'h444),.margin_status(16'h9c38),
            .correctable(2'd0),.fatal_error(2'd0),.errors(errors[p]),.bridge_reset(bridge_reset[p]),
            .tx_valid(tx_valid[p]),.tx_ready(rx_ready[1-p]),.tx_tlp(tx[p]),.tx_dwords(size[p]),
            .rx_tlp_valid(tx_valid[1-p]),.rx_ready(rx_ready[p]),.rx_tlp(tx[1-p]),.rx_dwords(size[1-p]),
            .posted_cfg(policy),.rx_posted_cfg(policy),.io_cfg,.rx_oversize(2'b00),.rejected_poison(2'b00),
            .rx_np_upstream(upstream_np(tx[1-p][T+:128],policy,io_cfg)),.old_post(1'b0),
            .rx_cpl_prior(4'd0),.rx_cpl_level(7'd0),.transactions_pending(busy[p]),.bar0(bar[p]),.bdf(bdf[p]),
            .csr_write(p==RP && csr_write),.csr_addr(addr),.csr_be(4'hf),.csr_wdata(wdata),.csr_rdata(csr[p]),
            .req_valid(issue[p]),.req_op(operation),.req_target(16'h0100),.req_cookie(request_id),
            .req_addr(cfg ? 64'(addr) : 64'(base(p))),.req_len(cfg ? 11'd1 : 11'(FIRST+1)),
            .req_first_be(cfg ? 4'hf : 4'hc),.req_last_be(cfg ? 4'h0 : 4'h3),.req_data(W'(wdata)),
            .req_ready(req_ready[p]),.req_error(req_error[p]),.rsp_valid(rsp_valid[p]),.rsp_ready(take[p]),
            .rsp_status(status[p]),.rsp_cookie(cookie[p]),.rsp_data(result[p]),.rsp_len(length[p]),
            .rsp_byte_count(bytes[p]),.rsp_lower(lower[p]),.rsp_last(last[p]),.rsp_poisoned(poisoned[p]),
            .mem_p_ready(1'b1),.mem_np_valid(mem_valid[p]),.mem_np_ready(1'b1),.mem_np_addr(mem_addr[p]),
            .mem_np_len(mem_len[p]),.mem_np_first_be(first_be[p]),.mem_np_last_be(last_be[p]),
            .mem_np_write(mem_write[p]),.mem_np_io(mem_io[p]),.mem_rsp_ready(mem_ready[p]),
            .mem_rsp_valid(answer[p]),.mem_abort(answer[p] && old_ur && OLD_ABORT),.mem_rdata(data),
            .irq_valid(1'b0),.turn_off(1'b0));
    end

    // Check offers on the sampling edge, including every cycle of backpressure.
    task automatic beat(input bit [1:0] pending=0, responses=0, commands=0, waiting=0, cpls=0);
        logic [127:0] h;
        logic [10:0] n;
        logic [12:0] count;
        logic [6:0] lo;
        logic [15:0] token;
        logic [W-1:0] value;
        bit final_dw;
        @(posedge clk);
        if ({busy,rsp_valid,mem_valid,mem_ready,req_error,errors[RP],errors[EP]}!==
            {pending,responses,commands,waiting,10'b0})
            $fatal(1,"t=%0t pending=%b responses=%b commands=%b waiting=%b",$time,busy,rsp_valid,mem_valid,mem_ready);
        for (int p=0;p<2;p++) begin
            if (tx_valid[p]!=={cpls[p],issue[p],1'b0}) $fatal(1,"p%0d stray or lost TX %b",p,tx_valid[p]);
            if (issue[p]) begin
                h=request_header(cfg ? CFG_WR : MRD,cfg ? addr : base(p),16'h0100,p ? 0 : 16'h0100,
                                 0,0,cfg ? 1 : FIRST+1,cfg ? 15 : 12,cfg ? 0 : 3);
                if (cfg) h[127:96]=wdata;
                if ({req_ready[p],rx_ready[1-p][1],size[p][21:11],tx[p][T+:128]}!==
                    {2'b11,cfg ? 11'd4 : 11'd3,h}) $fatal(1,"p%0d request %h",p,tx[p][T+:128]);
            end
            if (commands[p] && {mem_write[p],mem_io[p],mem_addr[p],mem_len[p],last_be[p],first_be[p]}!==
                {2'b00,64'(base(1-p)+(tail ? 4*FIRST : 0)),11'(tail ? 1 : FIRST),
                 tail ? 8'h03 : FIRST==1 ? 8'h0c : 8'hfc}) $fatal(1,"p%0d split command",p);
            if (cpls[p]) begin
                n=cfg ? 0 : tail ? 1 : FIRST;
                count=cfg ? 4 : tail ? 2 : FIRST*4;
                lo=cfg || tail ? 0 : 7'(OFFSET+2);
                // Tag 0, wire-order Requester and Completer IDs, SC.
                h[95:0]={1'b0,lo,8'b0,16'(p),count[7:0],4'd0,count[11:8],16'(1-p),
                         n[7:0],6'b0,n[9:8],8'b0,cfg ? CPL : CPLD};
                if ({rx_ready[1-p][2],size[p][32:22],tx[p][2*T+:96]}!=={1'b1,11'(3+n),h[95:0]} ||
                    (!cfg && tx[p][2*T+96+:W]!==payload(p,tail,fresh)))
                    $fatal(1,"p%0d Completion %h expected %h",p,tx[p][2*T+:96],h[95:0]);
            end
            if (responses[p]) begin
                final_dw=!cfg && !pending[p];
                token=old_ur ? 16'habc1 : key(p,fresh,cfg,addr);
                n=cfg || old_ur ? 0 : final_dw ? 1 : FIRST;
                count=old_ur ? 2 : cfg ? 4 : final_dw ? 2 : FIRST*4;
                lo=old_ur || cfg || final_dw ? 0 : 7'(OFFSET+2);
                value=n==0 ? '0 : payload(1-p,final_dw,fresh);
                if ({cookie[p],status[p],length[p],bytes[p],lower[p],last[p],poisoned[p],result[p]}!==
                    {token,old_ur ? UR : SC,n,count,lo,old_ur || cfg || final_dw,1'b0,value})
                    $fatal(1,"p%0d cookie=%h status=%d length=%d bytes=%d lower=%h",p,cookie[p],status[p],length[p],bytes[p],lower[p]);
            end
        end
        @(negedge clk);
    endtask

    task automatic local_write(input bit [11:0] off, input bit [31:0] d);
        addr=off; wdata=d; csr_write=1; beat(); csr_write=0;
    endtask
    task automatic configure(input bit [11:0] off, input bit [31:0] d);
        cfg=1; addr=off; wdata=d; issue=2;
        // On the first new request drain both the UR and the old, untagged reply.
        take=old_ur ? 2 : 0; answer=take;
        beat(0,take,0,answer);
        issue=0; answer=0; old_ur=0;
        beat(2,0,0,0,1);
        take=2; beat(0,2); take=0;
    endtask
    task automatic read_pair;
        cfg=0; tail=0; issue=3; beat(); issue=0;
        beat(3,0,3);
        answer=3; beat(3,0,0,3); answer=0;
        beat(3,0,0,0,3);
        tail=1; beat(3,3,3);
    endtask

    initial begin
        repeat(2) @(negedge clk); rst_n=1; phase=L0;
        local_write('h018,'h10100);
        local_write('h020,'h8ff08000);
        local_write('h004,6);
        local_write('h068,DEVICE_CTL);
        for (int pass=0;pass<2;pass++) begin
            fresh=pass;
            configure('h010,'h81234000);
            configure('h068,DEVICE_CTL);
            configure('h004,6);
            if ({port[EP].dut.mrrs,port[EP].dut.mps,port[RP].dut.mrrs,port[RP].dut.mps} !==
                {2{DEVICE_CTL[14:12],DEVICE_CTL[7:5]}}) $fatal(1,"negotiated read limits");
            read_pair();
            if (!fresh) begin
                addr='h03c; wdata='h400000; csr_write=1;
                beat(3,3,0,3); csr_write=0;
                if (state!==HOT_RESET) $fatal(1,"missing Secondary Bus Reset");
                // DL_Down. RP consumes SC while enqueuing UR. EP cancels both directions.
                take=2; beat(3,2,0,2); take=0; old_ur=1;
                if ({bar[EP],bdf[EP],port[EP].dut.registers.command,port[EP].dut.registers.dev_ctl}
                    !=={96'b0,16'h2810}) $fatal(1,"EP configuration survived reset");
                phase=DET_QUIET; wdata=0; csr_write=1; beat(0,2,0,2); csr_write=0;
                phase=CFG_COMPLETE; beat(0,2,0,2);
                phase=L0;
            end
        end
        take=3; answer=3; beat(3,3,0,3); answer=0;
        beat(3,0,0,0,3);
        beat(0,3); take=0;
        addr='h01c; beat();
        if (csr[RP][31:16]!==0) $fatal(1,"stale Secondary Status %h",csr[RP]);
        $display("PASS bidirectional split reset MPS=%0d MRRS=%0d old_abort=%b Tag 0, old UR and host reply",
                 MPS,MAX_PAYLOAD,OLD_ABORT);
        $finish;
    end
endmodule
