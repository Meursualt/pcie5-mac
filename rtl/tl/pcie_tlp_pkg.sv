package pcie_tlp_pkg;
    // Application opcodes. A configuration access becomes Type 0 on the
    // secondary bus and Type 1 for a bus behind it.
    localparam logic [2:0] MRD=0, MWR=1, CFG_RD=2, CFG_WR=3, IO_RD=4, IO_WR=5;
    localparam logic [2:0] SC=0, UR=1, CRS=2, CA=4, TIMEOUT=7;
    localparam logic [7:0] CPL=8'h0a, CPLD=8'h4a;
    // Snapshot the RP's routing policy when a Posted packet arrives.
    typedef struct packed {
        logic [2:0] mps;
        logic memory_enable;
        logic [31:0] mem_window, pref_window, pref_upper_base, pref_upper_limit;
        logic master;
    } posted_cfg_t;
    localparam int POST_CFG_W=$bits(posted_cfg_t);
    function automatic logic [15:0] swap16(input logic [15:0] x);
        return {x[7:0],x[15:8]};
    endfunction
    function automatic logic [31:0] swap32(input logic [31:0] x);
        return {swap16(x[15:0]),swap16(x[31:16])};
    endfunction
    function automatic logic [10:0] length_dw(input logic [31:0] dw0);
        logic [9:0] len;
        len={dw0[17:16],dw0[31:24]};
        return len==0 ? 11'd1024 : {1'b0,len};
    endfunction
    function automatic logic [10:0] packet_dw(input logic [31:0] dw0);
        return (dw0[5] ? 11'd4 : 11'd3)+(dw0[6] ? length_dw(dw0) : 0)+11'(dw0[23]);
    endfunction
    function automatic logic complete_poison(input logic [31:0] dw0, input logic [10:0] actual_dw);
        return dw0[6] && dw0[22] && packet_dw(dw0)==actual_dw;
    endfunction
    function automatic logic malformed_packet(input logic [31:0] dw0,
        input logic [10:0] actual_dw, input logic [2:0] mps);
        return packet_dw(dw0)!=actual_dw ||
               (dw0[6] && length_dw(dw0)>(11'd32<<mps));
    endfunction
    function automatic logic [1:0] first_offset(input logic [3:0] first_be);
        if (first_be[0]) return 0;
        if (first_be[1]) return 1;
        if (first_be[2]) return 2;
        return first_be[3] ? 3 : 0;
    endfunction
    function automatic logic [12:0] byte_count(input logic [10:0] len,
                                               input logic [3:0] first_be, last_be);
        logic [3:0] tail;
        logic [1:0] pad;
        tail=len==1 ? first_be : last_be;
        pad=tail[3] ? 0 : tail[2] ? 1 : tail[1] ? 2 : 3;
        return {len,2'b0}-13'(first_offset(first_be))-13'(pad);
    endfunction
    function automatic logic legal_be(input logic [10:0] len, input logic addr_bit2,
                                      input logic [3:0] f, l);
        if (len==1) legal_be=l==0;
        else if (len==2 && !addr_bit2) legal_be=f!=0 && l!=0;
        // The first mask reaches bit 3 without holes, the last reaches bit 0.
        else legal_be=&{f[3],l[0],((f<<1) | f)==f,((l>>1) | l)==l};
    endfunction
    function automatic logic [63:0] address_of(input logic [127:0] h);
        logic [63:0] address;
        address=h[5] ? {swap32(h[95:64]),swap32(h[127:96])} : {32'b0,swap32(h[95:64])};
        return {address[63:2],2'b0};
    endfunction
    // Type 1 memory windows have 1 MiB granularity. Comparing only the
    // implemented bits also covers a 64-bit window crossing 4 GiB.
    function automatic logic mem_downstream(input logic [63:0] a,
        input logic [31:0] mem_window, pref_window, pref_upper_base, pref_upper_limit);
        return (a[63:32]==0 && a[31:20]>=mem_window[15:4] && a[31:20]<=mem_window[31:20]) ||
               (a[63:20]>={pref_upper_base,pref_window[15:4]} &&
                a[63:20]<={pref_upper_limit,pref_window[31:20]});
    endfunction
    function automatic logic io_downstream(input logic [63:0] a,
                                           input logic [31:0] base, limit, input logic isa);
        return a>=64'(base) && a<=64'(limit) && !(isa && a<65536 && |a[9:8]);
    endfunction

    // Capture the RP's upstream decision for each NP request on arrival.
    // Type, syntax and error precedence are still resolved in the completer.
    function automatic logic upstream_np(input logic [127:0] h, input posted_cfg_t policy,
                                         input logic [41:0] io_cfg);
        logic [63:0] a;
        a=address_of(h);
        if (h[4:0]==5'h02)
            return policy.master && !(io_cfg[41] && io_downstream(a,{io_cfg[39:20],12'b0},
                                      {io_cfg[19:0],12'hfff},io_cfg[40]));
        return policy.master && !(policy.memory_enable && mem_downstream(a,policy.mem_window,
                       policy.pref_window,policy.pref_upper_base,policy.pref_upper_limit));
    endfunction

    function automatic logic [127:0] request_header(
        input logic [2:0] op, input logic [63:0] address,
        input logic [15:0] target, source, input logic type1,
        input logic [7:0] tag, input logic [10:0] words,
        input logic [3:0] first_be, last_be);
        logic [127:0] h;
        logic mem, cfg;
        mem=op==MRD || op==MWR;
        cfg=op==CFG_RD || op==CFG_WR;
        h=0;
        h[7:0]={1'b0,op[0],mem && |address[63:32],mem ? 5'h00 : cfg ? {4'b0010,type1} : 5'h02};
        h[17:16]=words[9:8]; h[31:24]=words[7:0];
        h[63:32]={last_be,first_be,tag,swap16(source)};
        if (cfg) h[95:64]={address[7:2],2'b0,4'b0,address[11:8],swap16(target)};
        else if (h[5]) h[127:64]={swap32(address[31:0]),swap32(address[63:32])};
        else h[95:64]=swap32(address[31:0]);
        return h;
    endfunction
    function automatic logic [95:0] completion_header(
        input logic [63:0] original, input logic [15:0] completer,
        input logic [2:0] status, input logic [10:0] words,
        input logic [12:0] remaining, input logic [6:0] lower_addr);
        logic [95:0] h;
        h=0;
        h[7:0]=words!=0 ? CPLD : CPL;
        h[0]=original[4:0]==5'h01; // CplLk for MRdLk
        h[15:11]=original[15:11]; // Tag extension and TC. IDO is disabled.
        h[21]=original[21];
        // No Snoop is Reserved for Translation Completions (Base 5.0 10.2.3).
        h[20]=original[20] && !(original[4:0]==0 && original[19:18]==1);
        h[17:16]=words[9:8]; h[31:24]=words[7:0];
        h[63:32]={remaining[7:0],status,1'b0,remaining[11:8],swap16(completer)};
        h[95:64]={1'b0,lower_addr,original[55:32]};
        return h;
    endfunction
    function automatic logic [127:0] message_header(input logic [15:0] source,
        input logic [2:0] route, input logic [7:0] code);
        return {64'b0,code,8'b0,swap16(source),24'b0,5'b00110,route};
    endfunction
endpackage
