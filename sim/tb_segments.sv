// Exercise the Completer at every MPS. A 4 KiB transfer encodes both
// Length and Byte Count as zero. Short end fragments retain byte enables.
module tb_segments;
    import pcie_tlp_pkg::*;
    localparam int T=8*(4096+20);
    localparam logic [63:0] BASE=64'h1_90000000;
    bit clk, rst_n, request, cpl_ready, mem_np_ready, mem_rsp_valid, mem_abort;
    bit [2:0] mps;
    bit [127:0] hdr;
    bit [32767:0] mem_rdata;
    wire [1:0] rx_ready;
    wire cpl_valid, mem_np_valid, mem_np_write, mem_rsp_ready, malformed;
    wire [T-1:0] cpl;
    wire [10:0] mem_np_len, cpl_len;
    wire [63:0] mem_np_addr;
    wire [3:0] mem_np_first_be, mem_np_last_be;
    always #5 clk=!clk;
    pcie_completer #(.MAX_PAYLOAD(4096)) dut(
        .clk,.rst_n,.dl_up(rst_n),.bdf(16'h210),.memory_enable(1'b1),.bus_master(1'b0),
        .io_enable(1'b0),.isa_enable(1'b0),.io_base(32'd0),.io_limit(32'd0),.bar0(BASE),
        .mem_window(32'd0),.pref_window(32'd0),.pref_upper_base(32'd0),.pref_upper_limit(32'd0),
        .mps,.np_oversize(1'b0),.rx_valid({request,1'b0}),.rx_ready,.rx_tlp({T'(hdr),T'(0)}),
        .rx_len({11'd4,11'd0}),.cfg_rdata(32'd0),.cpl_valid,.cpl_ready,.cpl,.cpl_len,.malformed,
        .mem_p_ready(1'b1),.mem_np_valid,.mem_np_write,.mem_np_ready,.mem_np_addr,.mem_np_len,.mem_np_first_be,.mem_np_last_be,
        .mem_rsp_valid,.mem_rsp_ready,.mem_abort,.mem_rdata);
    task automatic read(input int start, words, max_bytes, input bit partial, input int fail_at=-1);
        int a, left, count, remaining, n, lower;
        logic [3:0] f, l;
        a=start; left=words; count=0; remaining=words*4-(partial ? 5 : 0);
        mps=$clog2(max_bytes/128);
        hdr=request_header(MRD,BASE+start,0,16'h203,0,8'h76,words,partial ? 8 : 15,partial ? 3 : 15);
        request=1; #1;
        if (!rx_ready[1] || malformed) $fatal(1,"MRd rejected");
        @(negedge clk); request=0;
        while (left>0) begin
            n=(max_bytes-a%128)/4;
            if (n>left) n=left;
            f=partial && count==0 ? 8 : (partial && left==1 ? 3 : 15);
            l=n==1 ? 0 : (partial && n==left ? 3 : 15);
            lower=a%128+(count==0 && partial ? 3 : 0);
            repeat(2) begin
                if (!mem_np_valid || mem_np_write || mem_np_addr!==BASE+a || mem_np_len!==n ||
                    {mem_np_last_be,mem_np_first_be}!=={l,f})
                    $fatal(1,"MPS=%0d at %0d expected %0d DW, got %0d",max_bytes,a,n,mem_np_len);
                @(negedge clk);
            end
            mem_np_ready=1; @(negedge clk); mem_np_ready=0;
            if (!mem_rsp_ready) $fatal(1,"missing response");
            for (int i=0;i<n;i++) mem_rdata[32*i+:32]=32'h81700000+a+4*i;
            mem_abort=count==fail_at; mem_rsp_valid=1;
            @(negedge clk); mem_rsp_valid=0;
            repeat(2) begin
                if (!cpl_valid || cpl_len!==(mem_abort ? 3 : n+3) ||
                    cpl[7:0]!==(mem_abort ? CPL : CPLD) || cpl[55:53]!==(mem_abort ? CA : SC) ||
                    {cpl[51:48],cpl[63:56]}!==remaining[11:0] || cpl[94:88]!==lower[6:0] ||
                    cpl[87:64]!==24'h760302 || (!mem_abort && {cpl[17:16],cpl[31:24]}!==n[9:0]))
                    $fatal(1,"MPS=%0d Cpl%0d header %h",max_bytes,count,cpl[95:0]);
                @(negedge clk);
            end
            if (!mem_abort) for (int i=0;i<n;i++)
                if (cpl[96+i*32+:32]!==32'h81700000+a+4*i) $fatal(1,"payload DW%0d",i);
            count++; a+=n*4; left=mem_abort ? 0 : left-n;
            remaining-=n*4-(lower&3);
            if (left && a%128) $fatal(1,"split off RCB");
            mem_abort=0; cpl_ready=1; @(negedge clk); cpl_ready=0;
        end
        if (!rx_ready[1] || cpl_valid || mem_np_valid || (start==0 && words==1024 && count!=4096/max_bytes))
            $fatal(1,"completion count %0d",count);
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        for (int size=128;size<=4096;size*=2) begin
            read(0,1024,size,0);
            read(124,993,size,1);
            if (size<4096) read(0,size/4+1,size,1);
        end
        read(124,600,512,1,1);
        $display("PASS all six MPS: full page, unaligned, partial first and last DW, backpressure and late CA");
        $finish;
    end
    initial #30000 $fatal(1,"completion timeout");
endmodule
