module tb_completer;
    import pcie_tlp_pkg::*;
    bit clk, rst_n, dl_up, cpl_ready, mem_np_ready, mem_rsp_valid, mem_abort;
    bit [1:0] rx_valid;
    bit [2367:0] rx_tlp;
    bit [21:0] rx_len;
    bit [1023:0] mem_rdata;
    wire [1:0] rx_ready;
    wire cpl_valid, cfg_write, mem_np_valid, mem_np_write, mem_np_io, mem_rsp_ready;
    wire [1:0] unsupported, poison;
    wire malformed, aborted, message_valid, completer_busy;
    wire [1183:0] cpl;
    wire [10:0] cpl_len, mem_np_len;
    wire [11:0] cfg_addr;
    wire [3:0] cfg_be, mem_np_first_be, mem_np_last_be;
    wire [31:0] cfg_wdata;
    wire [15:0] cfg_target;
    wire [63:0] mem_np_addr;
    wire [31:0] mem_np_wdata;
    bit mem_p_ready;
    wire mem_p_valid;
    wire [63:0] mem_p_addr;
    wire [10:0] mem_p_len;
    wire [3:0] mem_p_first_be, mem_p_last_be;
    wire [1023:0] mem_p_data;
    wire [159:0] message;
    localparam logic [63:0] BAR=64'h1_00000000;
    bit memory_enable=1;
    bit [63:0] bar0=BAR;
    always #5 clk=!clk;

    pcie_completer #(.BAR0_BYTES(512)) dut(.*, .np_oversize(1'b0), .rx_posted_cfg({3'b0,memory_enable,bar0,65'b0}),
        .bdf(16'h0210), .bus_master(1'b0),
        .io_enable(1'b0),.isa_enable(1'b0),.io_base(32'd0),.io_limit(32'd0),
        .mem_window(32'd0),.pref_window(32'd0),.pref_upper_base(32'd0),.pref_upper_limit(32'd0),
        .mps(3'b0), .cfg_rdata(32'h00051234));

    task automatic request(input logic [127:0] hdr, input int size,
        input logic [31:0] value, input logic [3:0] events);
        rx_valid=2;
        rx_tlp[1184+:128]=hdr;
        rx_tlp[1184+96+:32]=hdr[5] ? hdr[127:96] : value;
        rx_len[21:11]=size;
        #1;
        if (!rx_ready[1] || {malformed,unsupported[1],poison[1],cfg_write}!==events)
            $fatal(1,"%m request classification %b expected %b",{malformed,unsupported[1],poison[1],cfg_write},events);
        @(negedge clk);
        rx_valid=0;
    endtask
    task automatic check_cpl(input int status, words, bytes, lo, input bit locked=0);
        #1;
        if (!cpl_valid || cpl[55:53]!==status[2:0] || cpl_len!=3+words ||
            cpl[15:11]!==rx_tlp[1184+11+:5] ||
            cpl[7:0]!=((words ? 8'h4a : 8'h0a) | locked) || cpl[31:24]!==words[7:0] ||
            {cpl[51:48],cpl[63:56]}!==bytes[11:0] || cpl[94:88]!==lo[6:0] ||
            cpl[47:32]!==16'h1002 || cpl[87:64]!==24'h761000)
            $fatal(1,"%m bad completion %h",cpl[95:0]);
        cpl_ready=1;
        @(negedge clk);
        cpl_ready=0;
    endtask
    task automatic serve(input int address, words, bes, value, input bit ca);
        #1;
        if (!mem_np_valid || mem_np_write || mem_np_addr!=BAR+address || mem_np_len!=words ||
            {mem_np_last_be,mem_np_first_be}!==bes[7:0]) $fatal(1,"%m read portion");
        mem_np_ready=1; @(negedge clk); mem_np_ready=0;
        if (!mem_rsp_ready) $fatal(1,"%m read response");
        mem_rdata=value; mem_abort=ca; mem_rsp_valid=1;
        #1;
        if (aborted!==ca) $fatal(1,"%m CA indication");
        @(negedge clk); mem_rsp_valid=0; mem_abort=0;
    endtask
    function automatic logic [127:0] hdr(input logic [2:0] kind,
        input logic [63:0] a, input int len, input logic [7:0] bes);
        return request_header(kind,a,16'h0210,16'h0010,0,8'h76,len[10:0],bes[3:0],bes[7:4]);
    endfunction
    initial begin
        logic [127:0] h;
        repeat(2) @(negedge clk);
        rst_n=1; dl_up=1;
        request(hdr(CFG_RD,0,1,15),3,0,0);
        if (cpl[127:96]!=32'h00051234) $fatal(1,"configuration read");
        check_cpl(SC,1,4,0);
        request(hdr(CFG_WR,12'h184,1,3),4,32'h55aa,1);
        if (cfg_addr!=12'h184 || cfg_be!=3 || cfg_wdata!=32'h55aa || cfg_target!=16'h0210)
            $fatal(1,"configuration write");
        check_cpl(SC,0,4,0);
        h=hdr(CFG_WR,4,1,15); h[22]=1;
        request(h,4,7,2);
        check_cpl(UR,0,4,0);
        h=hdr(CFG_RD,0,1,15); h[72]=1;
        request(h,3,0,4);
        check_cpl(UR,0,4,0);
        request(hdr(MRD,BAR+8,1,0),4,0,0);
        if (mem_np_valid) $fatal(1,"zero-byte read caused a side effect");
        check_cpl(SC,1,1,8);

        h=hdr(MRD,BAR+124,34,8'h1c); h[15:11]=5'b11011;
        request(h,4,0,0);
        serve(124,1,12,11,0);
        if (cpl[127:96]!=11) $fatal(1,"first fragment");
        rx_tlp[127:0]=hdr(MWR,BAR+16,1,15);
        rx_tlp[159:128]=32'h12345678; rx_len[10:0]=5; rx_valid=1; mem_p_ready=1;
        #1;
        if (!mem_p_valid || mem_np_valid || !rx_ready[0] || mem_p_addr!=BAR+16 ||
            mem_p_data[31:0]!=32'h12345678) $fatal(1,"blocked posted write");
        @(negedge clk); rx_valid=0; mem_p_ready=0;
        check_cpl(SC,1,131,126);
        serve(128,32,255,22,0);
        check_cpl(SC,32,129,0);
        serve(256,1,1,33,0);
        check_cpl(SC,1,1,0);
        h=hdr(MRD,BAR+32,1,6); h[14:12]=6;
        request(h,4,0,0);
        serve(32,1,6,0,1);
        check_cpl(CA,0,2,33);
        // The application waits for the later doorbell before accepting
        // the read. Keep both valid, then allow only Posted writes.
        request(hdr(MRD,BAR+64,1,15),4,0,0);
        repeat(4) @(negedge clk);
        rx_tlp[127:0]=hdr(MWR,BAR+96,1,15);
        rx_tlp[159:128]=32'hc0de1234; rx_valid=1;
        for (int i=0;i<6;i++) begin
            mem_p_ready=i>=2;
            mem_np_ready=i==5;
            #1;
            if (!mem_np_valid || mem_np_write || mem_np_addr!=BAR+64 || mem_np_len!=1 ||
                !mem_p_valid || mem_p_addr!=BAR+96 || mem_p_data[31:0]!=32'hc0de1234 ||
                {mem_p_last_be,mem_p_first_be}!=8'h0f || mem_p_len!=1 || rx_ready[0]!=mem_p_ready)
                $fatal(1,"Posted write and Non-Posted read coupled at cycle %0d",i);
            @(negedge clk);
        end
        if (!rx_ready[0] || !mem_p_valid || !mem_rsp_ready || mem_np_valid) $fatal(1,"read return stalled");
        mem_rsp_valid=1; mem_rdata=1024'hdeadbeef;
        @(negedge clk); rx_valid=0; mem_p_ready=0; mem_np_ready=0; mem_rsp_valid=0;
        if (cpl[127:96]!=32'hdeadbeef) $fatal(1,"read response data");
        check_cpl(SC,1,4,64);
        h=hdr(MRD,BAR+4096,2,255); h[14:12]=7;
        request(h,4,0,4);
        check_cpl(UR,0,8,0);
        request(hdr(MRD,BAR+4092,2,255),4,0,8);
        if (cpl_valid || mem_np_valid) $fatal(1,"malformed TLP processed");
        h=hdr(MRD,BAR+36,3,8'h3e); h[0]=1;
        request(h,4,0,4);
        check_cpl(UR,0,9,37,1);
        h=hdr(MRD,BAR+8,2,0); h[7:0]=8'h6c;
        request(h,6,0,4);
        check_cpl(UR,0,8,0);
        h=hdr(MRD,BAR+16,8,0); h[7:0]=8'h6e;
        request(h,12,0,4);
        check_cpl(UR,0,16,0);
        h=hdr(MRD,BAR+8,8,0); h[7:0]=8'h6e;
        request(h,12,0,8);
        if (mem_np_valid || cpl_valid) $fatal(1,"CAS alignment");
        h=hdr(MRD,BAR+24,1,8'h37); h[8]=1; h[10]=1; h[14:12]=3; h[21:20]=3;
        request(h,4,0,0);
        serve(24,1,15,44,0);
        if (cpl[10] || cpl[21:20]!=3) $fatal(1,"IDO or attribute");
        check_cpl(SC,1,4,24);
        request(hdr(MRD,BAR+508,1,15),4,0,0);
        serve(508,1,15,77,0); check_cpl(SC,1,4,124);
        // The request itself is unchanged across configuration writes.
        memory_enable=0;
        request(hdr(MRD,BAR+508,1,15),4,0,4); check_cpl(UR,0,4,124);
        memory_enable=1; bar0=BAR+512;
        request(hdr(MRD,BAR+508,1,15),4,0,4); check_cpl(UR,0,4,124);
        bar0=BAR;
        request(hdr(MRD,BAR+508,1,15),4,0,0);
        serve(508,1,15,78,0); check_cpl(SC,1,4,124);
        request(hdr(MRD,BAR+508,2,255),4,0,4);
        if (mem_np_valid) $fatal(1,"partial read beyond BAR");
        check_cpl(UR,0,8,124);
        rx_tlp[127:0]=hdr(MWR,BAR+508,2,255); rx_len[10:0]=6; rx_valid=1;
        #1;
        if (mem_p_valid || !unsupported[0] || !rx_ready[0] || malformed) $fatal(1,"write beyond BAR");
        @(negedge clk); rx_valid=0;
        $display("PASS completer: config, poison, TC echo, 10-bit Tag, RCB split, parallel writes with stalled reads, UR and CA");
        $finish;
    end
    initial #10000 $fatal(1,"completion timeout");
endmodule
