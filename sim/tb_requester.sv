module tb_requester #(parameter bit ROOT=1, CFG_SCAN=0, parameter int TAGS=4, parameter bit BCM_END=0);
    import pcie_tlp_pkg::*;
    bit clk, rst_n, dl_up, dl_active, tick_us, rcb_128;
    always #5 clk=!clk;
    bit req_valid, rsp_ready, cpl_valid;
    bit [2:0] req_op;
    bit [63:0] req_addr;
    bit [15:0] req_target, req_cookie;
    bit [10:0] req_len, cpl_len;
    bit [3:0] req_first_be, req_last_be;
    bit [1023:0] req_data;
    wire req_ready, req_error, rsp_valid, rsp_poisoned, rsp_last, unexpected_cpl, malformed_cpl;
    wire transactions_pending, cpl_timeout, cpl_ready;
    wire [2:0] rsp_status;
    wire [15:0] rsp_cookie;
    wire [10:0] rsp_len;
    wire [12:0] rsp_byte_count;
    wire [6:0] rsp_lower;
    wire [1023:0] rsp_data;
    wire [1:0] tx_valid;
    bit [1:0] tx_ready;
    wire [2367:0] tx_tlp;
    wire [21:0] tx_len;
    bit [1183:0] cpl;
    logic [127:0] sent;
    pcie_requester #(.ROOT_PORT(ROOT),.TAGS(TAGS)) req(.*,.cpl_oversize(1'b0),.cpl_tick_us(tick_us),.wire_pending(),.rx_post_pop(1'b0),.rx_cpl_prior('0),.rx_cpl_level(7'(cpl_valid && !cpl_ready)),
        .bdf(16'h0010),.bus_master(1'b1),.memory_enable(1'b1),.io_enable(1'b1),.d3hot(1'b0),.timeout_disable(1'b0),
        .isa_enable(1'b0),.mps(3'd0),.mrrs(3'd5),.secondary_bus(8'd2),.subordinate_bus(8'd3),
        .io_base(32'h00001000),.io_limit(32'h00001fff),
        .mem_window(32'h8ff08000),.pref_window(32'hfff10001),
        .pref_upper_base(32'd1),.pref_upper_limit(32'd1));
    task automatic issue(input logic [2:0] operation, input logic [63:0] address,
        input int words, input logic [7:0] bes, input int key, input bit rejected);
        req_valid=1; req_op=operation; req_addr=address; req_len=words;
        {req_last_be,req_first_be}=bes; req_cookie=key;
        #1;
        if (!req_ready || req_error!==rejected || (rejected && |tx_valid))
            $fatal(1,"%m invalid request decision for op=%0d address=%h",operation,address);
        if (!rejected) begin
            if (tx_valid!==(!dl_up ? 0 : operation==MWR ? 1 : 2)) $fatal(1,"%m TX class");
            sent=operation==MWR ? tx_tlp[127:0] : tx_tlp[1184+:128];
            if (|tx_valid && sent[14:12]!==0) $fatal(1,"local request TC");
        end
        @(negedge clk);
        req_valid=0;
    endtask
    task automatic complete(input int tag, status, words, bytes, lo, value, input int fault,
                            input logic [2:0] attr=0, input bit bcm=0, input logic [2:0] tc=0,
                            input logic [9:0] no_data_len=0);
        cpl=0;
        cpl[7:0]=words ? 8'h4a : 8'h0a;
        {cpl[17:16],cpl[31:24]}=words ? words[9:0] : no_data_len;
        cpl[14:12]=tc;
        {cpl[10],cpl[21:20]}=attr;
        cpl[47:32]=16'h0002;
        cpl[55:48]={status[2:0],bcm,bytes[11:8]};
        cpl[63:56]=bytes;
        cpl[79:64]=16'h1000; cpl[87:80]=tag; cpl[94:88]=lo;
        cpl[127:96]=value;
        cpl_len=3+words; cpl_valid=1;
        #1;
        if ({unexpected_cpl,malformed_cpl}!==fault[1:0]) $fatal(1,"%m wrong completion check");
        @(negedge clk); cpl_valid=0;
    endtask
    task automatic pop(input int key, words, value, input bit last, input int status);
        if (!rsp_valid || rsp_cookie!==key[15:0] || rsp_len!==words[10:0] ||
            rsp_status!==status[2:0] || rsp_last!==last || (words!=0 && rsp_data[31:0]!==value))
            $fatal(1,"%m unexpected response cookie=%h status=%0d len=%0d",rsp_cookie,rsp_status,rsp_len);
        rsp_ready=1;
        @(negedge clk); rsp_ready=0;
    endtask
    task automatic refill;
        int w;
        w=ROOT ? 32 : 16;
        // The queue contains 64 results. Hold a two-slot read through
        // the first pop. It must transfer on the second, before slot 3.
        req_valid=1; req_op=MRD; req_addr=32'h80003000; req_cookie=31;
        req_len=2*w; req_first_be=15; req_last_be=15;
        for (int i=0;i<2;i++) begin
            rsp_ready=1; #1;
            if (req_error || req_ready!==i[0] || tx_valid!==(i ? 2 : 0))
                $fatal(1,"read capacity on release %0d",i);
            if (ROOT) pop(i ? 21 : 29,w,i ? 0 : 100,0,SC);
            else pop(23,w,i,0,SC);
        end
        req_valid=0;
        complete(0,SC,w,8*w,0,501,0);
        complete(0,SC,w,4*w,ROOT ? 0 : 64,502,0);
        if (ROOT) begin
            // A local UR may replace the consumed head even when the
            // read and write pointers identify the same physical slot.
            dl_up=0; dl_active=0;
            req_valid=1; req_op=CFG_RD; req_len=1; req_last_be=0;
            req_target=16'h0200; req_addr=0; req_cookie=32; #1;
            if (req_ready) $fatal(1,"down-link response overflow");
            rsp_ready=1; #1;
            if (!req_ready || req_error || |tx_valid) $fatal(1,"local UR blocked");
            pop(29,32,101,0,SC);
            req_valid=0; dl_up=1; dl_active=1;
            pop(21,32,1,0,SC);
            for (int i=2;i<32;i++) begin
                pop(29,32,100+i,i==31,SC);
                pop(21,32,i,i==31,SC);
            end
        end else for (int i=2;i<64;i++) pop(23,16,i,i==63,SC);
        pop(31,w,501,0,SC); pop(31,w,502,1,SC);
        if (ROOT) pop(32,0,0,1,UR);
        if (rsp_valid || transactions_pending) $fatal(1,"refill leak");
        $display("PASS %0d B RCB: 64 responses and same-cycle slot reuse",4*w);
    endtask

    task automatic change_rcb;
        // 60..131 spans three 64-byte regions or two 128-byte regions.
        issue(MRD,32'h8000003c,18,8'hff,51,0);
        rcb_128=1;
        issue(MRD,32'h8000003c,18,8'hff,52,0);
        if (req.reserved!=5) $fatal(1,"wrong mixed RCB reservation");
        complete(0,SC,1,72,60,501,0);
        rcb_128=0;
        complete(1,SC,1,72,60,999,1);
        complete(1,SC,17,72,60,502,0);
        complete(0,SC,16,68,64,503,0);
        complete(1,SC,1,4,0,504,0);
        complete(0,SC,1,4,0,505,0);
        pop(51,1,501,0,SC); pop(52,17,502,0,SC);
        pop(51,16,503,0,SC); pop(52,1,504,1,SC); pop(51,1,505,1,SC);
        if (transactions_pending || req.reserved || rsp_valid) $fatal(1,"mixed RCB leak");
        $display("PASS simultaneous 64 and 128 B RCB reads across Link Control changes");
    endtask

    task automatic modified_count;
        // A PCI-X bridge returns only 2 enabled bytes before a 128 B
        // boundary. The application still needs the total remaining 128.
        issue(MRD,32'h8000007c,33,8'h3c,41,0);
        issue(MRD,32'h80000140,1,8'h05,42,0);
        // Isolated location mismatches are Unexpected. A simultaneous
        // wrong TC, wrong split size or a second BCM is Malformed.
        complete(0,SC,1,1,126,90,2,0,1);
        complete(0,SC,1,128,122,90,2);
        complete(0,SC,1,129,122,90,2);
        complete(0,SC,1,129,122,90,1,0,0,1);
        complete(0,SC,2,129,122,90,1);
        if (rsp_valid || !transactions_pending) $fatal(1,"misplaced first fragment");
        complete(0,SC,1,2,126,91,0,0,1);
        if (rsp_byte_count!=128 || rsp_lower!=126) $fatal(1,"modified first count");
        complete(1,SC,1,3,64,92,0,0,1);
        complete(0,SC,32,126,0,93,1,0,1);
        complete(0,SC,32,126,4,93,2);
        complete(0,SC,32,127,0,93,2);
        complete(0,SC,32,126,0,94,0);
        pop(41,1,91,0,SC);
        if (rsp_byte_count!=3) $fatal(1,"interleaved BCM");
        pop(42,1,92,1,SC);
        if (rsp_byte_count!=126 || rsp_lower!=0) $fatal(1,"remaining bytes");
        pop(41,32,94,1,SC);
        if (transactions_pending || req.reserved!=0) $fatal(1,"BCM tag or slot leak");
    endtask
    task automatic modified_count_abort;
        // PCI-X bridge: only byte 127 precedes the first RCB (2.3.1.1).
        issue(MRD,32'h8000007c,34,8'h18,43,0);
        complete(0,SC,1,1,127,32'ha5000000,0,0,1);
        if ({transactions_pending,rsp_valid,rsp_byte_count,rsp_lower}!=={2'b11,13'd130,7'd127})
            $fatal(1,"BCM first byte");
        // CA has a three-DW header and undefined Length. Keep the application stalled.
        complete(0,CA,0,129,0,0,0,0,0,0,10'h3ff);
        if ({transactions_pending,req.reserved}!=='0) $fatal(1,"CA retained read resources");
        // Inject the next otherwise valid fragment before any Tag reuse (2.3.2).
        complete(0,SC,32,129,0,32'hdeadbeef,2);
        if ({rsp_byte_count,rsp_lower,rsp_poisoned}!=={13'd130,7'd127,1'b0}) $fatal(1,"BCM response changed");
        pop(43,1,32'ha5000000,0,SC);
        if ({rsp_byte_count,rsp_lower,rsp_poisoned}!=={13'd129,7'd0,1'b0}) $fatal(1,"CA remaining bytes");
        pop(43,0,0,1,CA);
        if ({rsp_valid,transactions_pending,req.reserved}!=='0) $fatal(1,"late fragment accepted");
        $display("PASS BCM first byte, CA termination and late Completion discard");
    endtask
    task automatic tag_pressure;
        logic [127:0] cfg[0:TAGS-1];
        for (int i=0;i<TAGS;i++) begin
            issue(MRD,64'h80000000+128*i,1,15,256+i,0);
            if (sent[55:48]!=i) $fatal(1,"expected free Tag %0d",i);
        end
        req_valid=1; #1;
        if (req_ready || tx_valid[1]) $fatal(1,"allocated while all Tags busy");
        req_valid=0;
        // Leave the odd Tags busy. Return even Tags in descending order
        // and refill in ascending order. Every remaining read expires together.
        for (int i=TAGS-2;i>=0;i-=2) begin
            complete(i,SC,1,4,0,i,0);
            pop(256+i,1,i,1,SC);
        end
        for (int i=0;i<TAGS;i+=2) begin
            issue(MRD,64'h80001000+128*i,1,15,512+i,0);
            if (sent[55:48]!=i) $fatal(1,"sparse allocation Tag %0d",i);
        end
        tick_us=1; repeat(20000) @(negedge clk); tick_us=0;
        for (int i=0;i<TAGS;i++) begin
            if (!cpl_timeout || cpl_ready) $fatal(1,"missing timeout for Tag %0d",i);
            @(negedge clk);
        end
        for (int i=0;i<TAGS;i++) pop((i%2 ? 256 : 512)+i,0,0,1,TIMEOUT);
        if (ROOT) begin
            req_target=16'h0200;
            for (int i=0;i<TAGS;i++) begin
                req_data[31:0]=i;
                issue(i%2 ? CFG_WR : CFG_RD,4*i,1,15,768+i,0);
                cfg[i]=sent;
            end
            tx_ready=0;
            for (int i=TAGS-1;i>=0;i--) complete(i,CRS,0,4,0,0,0);
            // The DL interface can leave ready high before it accepts
            // TLPs. No CRS replacement has transferred during this gap.
            dl_active=0; tx_ready=3;
            repeat (TAGS) begin
                #1;
                if (tx_valid[1] || rsp_valid) $fatal(1,"premature CRS retry");
                @(negedge clk);
            end
            dl_active=1; #1;
            for (int i=0;i<TAGS;i++) begin
                if (!tx_valid[1] || tx_tlp[1184+:128]!==cfg[i] || tx_len[21:11]!=3+i%2)
                    $fatal(1,"wrong CRS retry for Tag %0d",i);
                @(negedge clk);
            end
            for (int i=TAGS-1;i>=0;i--) begin
                complete(i,SC,1-i%2,4,0,i,0);
                pop(768+i,1-i%2,i,1,SC);
            end
        end
        if (transactions_pending || req.reserved || rsp_valid) $fatal(1,"pending Tag or response");
        $display("PASS %0d Tags: sparse reuse, concurrent timeouts, CRS=%b",TAGS,ROOT);
    endtask
    // A non-ARI link has exactly one Device, with up to eight Functions.
    task automatic scan_devices;
        tx_ready=0; req_valid=1; req_len=1;
        for (int i=1;i<=65;i++) begin
            req_target={8'd2,5'(1+(i-1)%31),i[2:0]};
            req_cookie=i; req_op=i[0] ? CFG_RD : CFG_WR; req_first_be=i[3:0];
            #1;
            if (req_error || |tx_valid || transactions_pending || req_ready!==(i<=64))
                $fatal(1,"direct probe %h ready=%b error=%b TX=%b",req_target,req_ready,req_error,tx_valid);
            if (i==65) begin
                rsp_ready=1; #1;
                if (!req_ready || req_error || |tx_valid || rsp_data!==1024'hffffffff)
                    $fatal(1,"full local UR queue");
                pop(1,0,0,1,UR);
            end else @(negedge clk);
        end
        req_valid=0;
        for (int i=2;i<=65;i++) begin
            if (rsp_data!==(i[0] ? 1024'hffffffff : '0) || rsp_byte_count!==4 ||
                rsp_lower!==0 || rsp_poisoned || transactions_pending) $fatal(1,"local UR %0d",i);
            pop(i,0,0,1,UR);
        end
        tx_ready=3;
        req_target=16'h0207;
        issue(CFG_RD,12'hffc,1,5,66,0);
        if (sent[95:64]!==32'hfc0f0702 || sent[7:0]!=4) $fatal(1,"Type 0 Function 7");
        complete(0,UR,0,4,0,0,0); pop(66,0,0,1,UR);
        req_target=16'h03ff;
        issue(CFG_WR,12'hffc,1,10,67,0);
        if (sent[95:64]!==32'hfc0fff03 || sent[7:0]!=8'h45) $fatal(1,"Type 1 Device 31");
        complete(0,UR,0,4,0,0,0); pop(67,0,0,1,UR);
        req_target=16'h0208;
        issue(CFG_WR,0,1,8'h1f,68,1);
        if (rsp_valid || transactions_pending) $fatal(1,"unexpected response");
        $display("PASS RP configuration scan: local UR for Devices 1-31, Type 0/1 and queue reuse");
    endtask
    task automatic requester_tests;
        tag_pressure();
        modified_count();
        if (!ROOT) begin
            change_rcb();
            issue(MRD,64'h10000003c,34,8'h3c,17,0);
            complete(0,SC,1,132,62,1,0);
            complete(0,SC,32,130,64,2,0);
            complete(0,SC,1,2,64,3,0);
            pop(17,1,1,0,SC); pop(17,32,2,0,SC); pop(17,1,3,1,SC);
            issue(MRD,64'h100001000,1024,8'hff,23,0);
            req_len=1; req_last_be=0; req_valid=1; #1;
            if (req_ready || |tx_valid) $fatal(1,"host RCB overcommit");
            req_valid=0;
            for (int i=0;i<64;i++)
                complete(0,SC,16,4096-i*64,(i%2)*64,i,0);
            refill();
            $display("PASS endpoint requester: host splits at 64 B, mixed boundaries and full reservation");
            $finish;
        end
        issue(MRD,32'h8000003c,34,8'h3c,17,0);
        if (sent[95:0]!==96'h3c000080_3c001000_22000000) $fatal(1,"3DW header %h",sent);
        issue(MRD,64'h100001000,1,8'h0f,18,0);
        if (sent!==128'h00100000_01000000_0f011000_01000020) $fatal(1,"4DW header %h",sent);
        // A matching ID with a different TC is malformed. Keep the tag.
        for (int i=1;i<=7;i++) complete(1,SC,1,4,0,88,1,0,0,i);
        complete(1,SC,1,4,0,88,0);
        complete(0,SC,1,132,62,1,1);
        complete(0,SC,17,132,62,1,0);
        complete(0,SC,17,66,0,2,0);
        pop(18,1,88,1,SC);
        if (rsp_byte_count!=132 || rsp_lower!=62) $fatal(1,"split read BE");
        pop(17,17,1,0,SC); pop(17,17,2,1,SC);
        if (transactions_pending) $fatal(1,"tag leak");
        issue(MWR,32'h80000ffc,2,8'hff,0,1);
        issue(MRD,32'h80000004,2,8'h51,0,1);
        issue(MRD,32'h90000000,1,8'h0f,0,1);
        issue(MWR,32'h80000000,33,8'hff,0,1);
        req_data[31:0]=32'heddcaa99;
        issue(MWR,32'h80000000,1,8'h05,0,0);
        if (sent[127:96]!==32'heddcaa99 || sent[7:0]!=8'h40) $fatal(1,"write data");
        req_target=16'h0200;
        issue(CFG_RD,12'h104,1,8'h0f,19,0);
        if (sent[95:64]!==32'h04010002 || sent[7:0]!=4) $fatal(1,"config type 0");
        complete(0,SC,1,4,0,76,1,0,1);
        complete(0,CRS,0,4,0,0,0);
        tx_ready=0;
        #1;
        if (rsp_valid || !tx_valid[1] || sent!==tx_tlp[1184+:128]) $fatal(1,"CRS retry");
        complete(0,SC,1,4,0,76,2);
        if (rsp_valid || !tx_valid[1]) $fatal(1,"completion accepted before CRS retry");
        tx_ready=3;
        @(negedge clk);
        complete(0,SC,1,4,0,77,0);
        pop(19,1,77,1,SC);
        req_target=16'h0208;
        issue(CFG_RD,0,1,8'h1f,0,1);
        req_target=16'h0310;
        issue(CFG_WR,4,1,3,20,0);
        if (sent[7:0]!=8'h45) $fatal(1,"config type 1");
        complete(0,UR,0,4,0,0,0);
        pop(20,0,0,1,UR);
        issue(CFG_RD,0,1,15,25,0);
        complete(0,SC,1,3,0,0,1);
        complete(0,UR,0,4,0,0,0);
        if (rsp_data!==1024'hffffffff) $fatal(1,"absent configuration function");
        pop(25,0,0,1,UR);
        issue(CFG_RD,0,1,15,26,0);
        dl_up=0; dl_active=0; @(negedge clk);
        if (rsp_data!==1024'hffffffff) $fatal(1,"configuration lost link");
        pop(26,0,0,1,UR);
        issue(CFG_RD,0,1,15,27,0);
        if (rsp_data!==1024'hffffffff) $fatal(1,"configuration on down link");
        pop(27,0,0,1,UR);
        dl_up=1; dl_active=1; @(negedge clk);
        issue(MRD,32'h80000014,1,15,28,0);
        complete(0,SC,1,4,20,1,1,3);
        complete(0,CA,0,4,0,0,2);
        complete(0,SC,1,4,20,2,0,4);
        pop(28,1,2,1,SC);

        issue(MRD,32'h80001000,1024,8'hff,21,0);
        issue(MRD,32'h80002000,1024,8'hff,29,0);
        complete(7,SC,1,4,0,0,2);
        complete(0,SC,32,4095,0,0,2);
        for (int i=0;i<32;i++) begin
            complete(1,SC,32,4096-i*128,0,100+i,0);
            complete(0,SC,32,4096-i*128,0,i,0);
        end
        req_valid=1; req_len=1; req_last_be=0;
        #1;
        if (req_ready || |tx_valid) $fatal(1,"completion storage overcommitted");
        req_valid=0;
        issue(MWR,32'h80002100,1,15,30,0);
        refill();
        issue(MRD,32'h80001000,1,0,22,0);
        complete(0,SC,1,1,0,0,0);
        pop(22,1,0,1,SC);
        issue(MRD,32'h80002000,1,15,24,0);
        complete(0,7,0,4,0,0,0);
        pop(24,0,0,1,UR);
        issue(MRD,32'h80002000,1,15,23,0);
        tick_us=1;
        repeat (19999) @(negedge clk);
        if (cpl_timeout) $fatal(1,"early timeout");
        @(negedge clk);
        cpl_valid=1;
        #1;
        if (!cpl_timeout || cpl_ready) $fatal(1,"timeout starved by input");
        @(negedge clk);
        if (!cpl_ready || !unexpected_cpl) $fatal(1,"late completion");
        cpl_valid=0;
        pop(23,0,0,1,TIMEOUT);
        $display("PASS requester: addressing, BE, split/reordered reads, CRS, reservation and timeout");
    endtask
    initial begin
        repeat(3) @(negedge clk);
        rst_n=1; dl_up=1; dl_active=1; tx_ready=3;
        @(negedge clk);
        if (BCM_END) modified_count_abort();
        else if (CFG_SCAN) scan_devices();
        else requester_tests();
        $finish;
    end
    initial #500000 $fatal(1,"requester timeout");
endmodule
