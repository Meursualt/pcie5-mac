package pcie_dl_pkg;
    // Framing tokens in wire order. Bit 0 goes on the link first.
    localparam logic [31:0] EDS_TOKEN=32'h0090801f, EDB_TOKEN=32'hc0c0c0c0;
    localparam logic [15:0] SDP_TOKEN=16'hacf0;
    localparam logic [7:0] ACK=8'h00, NAK=8'h10, FEATURE=8'h02,
        PM_L1=8'h20, PM_L23=8'h21, PM_ASPM=8'h23, PM_ACK=8'h24;
    localparam logic [1:0] POSTED=0, NONPOSTED=1, COMPLETION=2, INVALID=3;
    localparam logic [1:0] FC1=1, UPDATE=2, FC2=3;

    // Base 5.0 fig. 4-13. Only the length contributes to the frame CRC.
    function automatic logic [31:0] stp_token(input logic [10:0] length,
                                               input logic [11:0] seq);
        logic [3:0] crc;
        crc[0]=^(length & 11'b10011010111);
        crc[1]=^(length & 11'b11010111100);
        crc[2]=^(length & 11'b01101011110);
        crc[3]=^(length & 11'b00110101111);
        return {seq[7:0],crc,seq[11:8],^{length,crc},length[10:4],length[3:0],4'hf};
    endfunction
    function automatic logic [15:0] dllp_crc(input logic [31:0] packet);
        logic [15:0] c;
        c='1;
        for (int i=0;i<32;i++)
            c=(c>>1) ^ ((c[0]^packet[i]) ? 16'hd008 : 16'h0);
        return ~c;
    endfunction
    function automatic logic [31:0] crc_byte(input logic [31:0] state, input logic [7:0] data);
        logic [31:0] c;
        c=state;
        for (int i=0;i<8;i++)
            c=(c>>1) ^ ((c[0]^data[i]) ? 32'hedb88320 : 32'h0);
        return c;
    endfunction
    function automatic logic [31:0] seq_crc(input logic [11:0] seq);
        return crc_byte(crc_byte(32'hffffffff,{4'b0,seq[11:8]}),seq[7:0]);
    endfunction
    function automatic logic [31:0] ack_packet(input logic nak, input logic [11:0] seq);
        return {seq[7:0],4'b0,seq[11:8],8'b0,nak ? NAK : ACK};
    endfunction
    function automatic logic [2:0] scale_shift(input logic [1:0] encoding);
        return encoding==3 ? 4 : encoding==2 ? 2 : 0;
    endfunction
    function automatic logic [31:0] fc_packet(input logic [1:0] phase, cls,
                                              input logic [11:0] headers, input logic [15:0] data,
                                              input logic [1:0] hs, ds);
        logic [7:0] h;
        logic [11:0] d;
        h=8'(headers>>scale_shift(hs));
        d=12'(data>>scale_shift(ds));
        return {d[7:0],h[1:0],ds,d[11:8],hs,h[7:2],phase,cls,4'b0};
    endfunction

    // Base 5.0 Table 2-3. No TLP Prefixes or Trusted Configuration Space.
    function automatic logic [1:0] credit_class(input logic [7:0] fmt_type);
        casez (fmt_type)
            8'h40,8'h60,8'b0?11_0???: return POSTED;
            8'h0a,8'h4a,8'h0b,8'h4b: return COMPLETION;
            8'h00,8'h20,8'h01,8'h21,8'h02,8'h42,8'h04,8'h44,8'h05,8'h45,
            8'h4c,8'h6c,8'h4d,8'h6d,8'h4e,8'h6e: return NONPOSTED;
            default: return INVALID;
        endcase
    endfunction
    function automatic logic [8:0] data_credits(input logic [31:0] dw0);
        logic [9:0] dwords;
        dwords={dw0[17:16],dw0[31:24]};
        data_credits=9'((11'(dwords)+11'd3)>>2);
        if (dwords==0) data_credits=256;
        if (!dw0[6]) data_credits=0;
    endfunction
endpackage
