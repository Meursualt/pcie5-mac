package pcie_pkg;
    // PIPE carries the first symbol in the low byte. K codes are decoded.
    localparam logic [7:0] COM=8'hbc, STP=8'hfb, SDP=8'h5c, END_K=8'hfd,
        EDB=8'hfe, PAD=8'hf7, SKP=8'h1c, FTS=8'h3c, IDL=8'h7c, EIE=8'hfc;
    localparam logic [1:0] HDR_OS=2'b01, HDR_DATA=2'b10;
    localparam logic [7:0] TS1=8'h1e, TS2=8'h2d, TS1_ID=8'h4a, TS2_ID=8'h45,
        EIEOS=8'h00, EIOS=8'h66, SDS=8'he1, SKP_END=8'he1, SKP_CTL=8'h78;
    function automatic logic [7:0] skp_id(input logic [2:0] gen);
        return gen == 5 ? 8'h99 : 8'haa;
    endfunction

    localparam logic [3:0] OS_DATA=0, OS_TS1=1, OS_TS2=2, OS_SKP=3, OS_CTL=4,
        OS_EIEOS=5, OS_EIOS=6, OS_SDS=7, OS_FTS=8, OS_BAD=9;
    localparam logic [127:0] FTS_PATTERN=128'h8e8b8d80_7f88ec6e_25c9c6cc_c74e4755;
    function automatic logic [127:0] exit_pattern(input logic [2:0] gen);
        case (gen)
            2: return {TS1_ID,{14{EIE}},COM};
            3: return {8{16'hff00}};
            4: return {4{32'hffff0000}};
            default: return {2{64'hffffffff00000000}};
        endcase
    endfunction
    function automatic logic [127:0] sds_pattern(input logic [2:0] gen);
        return {{15{gen==5 ? 8'h87 : 8'h55}},SDS};
    endfunction

    // Table 4-23. d[6:0] is the command, d[14:7] its payload.
    function automatic logic [4:0] margin_crc(input logic [14:0] d);
        margin_crc[0]=^(d & 15'b011111001101001);
        margin_crc[1]=^(d & 15'b111110011010010);
        margin_crc[2]=^(d & 15'b100011111001101);
        margin_crc[3]=^(d & 15'b000111110011010);
        margin_crc[4]=^(d & 15'b001111100110100);
    endfunction

    // Base 5.0 sections 4.2.2.4 and 4.2.4.1. The seed index is fixed on
    // initial entry to Configuration.Idle, including after a lane reversal.
    function automatic logic [22:0] seed(input logic [2:0] lane);
        case (lane)
            0: return 23'h1dbfbc;
            1: return 23'h0607bb;
            2: return 23'h1ec760;
            3: return 23'h18c0db;
            4: return 23'h010f12;
            5: return 23'h19cfc9;
            6: return 23'h0277ce;
            7: return 23'h1bb807;
        endcase
    endfunction
endpackage
