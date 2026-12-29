module frame_scenario #(parameter int N=1, W=8) (input logic clk, output logic done);
    localparam int S=N*W/8, TW=1184, T=(S+19)/20, D=(S+7)/8;
    localparam logic [95:0] MEM=96'h00100000_0f563412_01000000;
    localparam logic [159:0] READ={32'h59a91fa1,MEM,32'hbc6a005f};
    localparam logic [63:0] ACK={16'had90,32'hbc0a0000,16'hacf0};
    logic rst_n, legacy, valid, is_dllp, step, pause_req, clear, raw, os_boundary;
    logic [TW-1:0] packet;
    logic [10:0] dwords;
    logic [11:0] seq;
    logic [31:0] lcrc;
    logic [3:0] offset;
    wire [S*8-1:0] data;
    wire [S-1:0] data_k;
    logic [S*8-1:0] injected;
    logic [S-1:0] injected_k;
    wire ready, sent_tlp, paused;
    wire [T-1:0] tv, bad;
    wire [T*TW-1:0] payload;
    wire [T*11-1:0] length;
    wire [T*12-1:0] number;
    wire [D-1:0] dv;
    wire [D*32-1:0] dllp;
    wire bad_dllp, framing_error, stream_end;
    wire [N-1:0] framing_lane;
    wire [4:0] lanes=N;
    pcie_tx_framer #(.LANES(N),.PIPE_WIDTH(W)) tx(.*, .new_end(), .link_up(!clear), .link_width(lanes),
        .dllp(packet[31:0]),.block_offset(offset),.busy());
    pcie_rx_framer #(.LANES(N),.PIPE_WIDTH(W)) rx(.clk,.rst_n,.clear,.legacy,.link_width(lanes),
        .valid(step),.block_start(offset==0),.os_boundary,.data(raw?injected:data),
        .data_k(raw?injected_k:data_k),.tlp_valid(tv),.bad_tlp(bad),.tlp(payload),
        .dwords(length),.seq(number),.dllp_valid(dv),.dllp,.bad_dllp,.framing_error,.stream_end,.framing_lane);
    int tlps, dllps, corrupt, ferrors, crc_errors, ends;
    logic [TW-1:0] expected;
    logic [11:0] expected_seq;
    logic [10:0] expected_len;
    task automatic tick;
        @(negedge clk);
        if (clear) offset=0;
        else if (step) offset=offset+W/8;
        for (int j=0;j<T;j++) if (tv[j]) begin
            if (bad[j]) corrupt++;
            else begin
                if (number[j*12+:12]!==expected_seq || length[j*11+:11]!==expected_len ||
                    payload[j*TW+:TW]!==expected)
                    $fatal(1,"%m wrong TLP %h, length %0d, seq %h",payload[j*TW+:96],
                        length[j*11+:11],number[j*12+:12]);
                tlps++;
            end
        end
        for (int j=0;j<D;j++) if (dv[j]) begin
            if (dllp[j*32+:32]!==32'hbc0a0000) $fatal(1,"%m DLLP mismatch");
            dllps++;
        end
        crc_errors+=bad_dllp;
        ferrors+=framing_error;
        ends+=stream_end;
    endtask
    task automatic send_packet(input bit dl, input int size);
        logic [159:0] sample, gold;
        int sent_bytes;
        sent_bytes=0; sample=0; is_dllp=dl; valid=1;
        if (dl) gold=legacy ? {8'hfd,16'had90,32'hbc0a0000,8'h5c} : ACK;
        else gold=legacy ? {8'hfd,32'h59a91fa1,MEM,16'hbc0a,8'hfb} : READ;
        while (sent_bytes<size) begin
            step=1;
            #1;
            if ((sent_bytes==0 || size-sent_bytes<S)!==ready) $fatal(1,"%m packet handshake");
            if (sent_tlp!==(!dl && sent_bytes+S>=size)) $fatal(1,"%m wrong retirement");
            for (int j=0;j<S;j++) begin
                if (sent_bytes+j<size && sent_bytes+j<20)
                    sample[8*(sent_bytes+j)+:8]=data[8*j+:8];
                if (legacy && sent_bytes+j>=size && (sent_bytes+j)/N==(size-1)/N &&
                    (!data_k[j] || data[8*j+:8]!=8'hf7)) $fatal(1,"%m missing PAD");
            end
            tick();
            sent_bytes+=S;
            valid=0; step=0;
            tick();
        end
        if (size<=20 && sample!==gold) $fatal(1,"%m emitted %h expected %h",sample,gold);
        step=1; tick();
    endtask
    task automatic inject(input logic [511:0] bytes, input int n);
        for (int j=0;j<n;j+=S) begin
            injected=bytes>>(8*j);
            tick();
        end
        injected=0;
        tick();
    endtask

    initial begin
        logic [175:0] cut;
        done=0; step=0; clear=1; rst_n=0; legacy=1; valid=0; raw=0; os_boundary=0;
        injected=0; injected_k=0; offset=0; pause_req=0;
        tlps=0; dllps=0; ferrors=0; corrupt=0; crc_errors=0; ends=0;
        repeat(2) @(negedge clk);
        rst_n=1; step=1; valid=1; is_dllp=1; packet=0;
        #1;
        if (ready || sent_tlp || |data || |data_k) $fatal(1,"%m traffic on down link");
        valid=0;
        for (int g=0;g<2;g++) begin
            legacy=g==0; clear=1; tick(); clear=0;
            packet=MEM; seq=12'habc; lcrc=32'h59a91fa1; dwords=3;
            expected=packet; expected_seq=seq; expected_len=3;
            send_packet(0,20);
            packet=32'hbc0a0000;
            send_packet(1,8);
            packet=128'h00100000_01000000_0f563412_20000060;
            for (int j=0;j<128;j++) packet[128+j*8+:8]=j;
            seq=12'hfff; lcrc=32'h3987f6b5; dwords=36;
            expected=packet; expected_seq=seq; expected_len=36;
            send_packet(0,152);
            if (tlps!=2*(g+1) || dllps!=g+1 || ferrors || crc_errors || corrupt)
                $fatal(1,"%m valid frame counts %0d/%0d bad=%0d errors=%0d",tlps,dllps,corrupt,ferrors);
            if (legacy) begin
                raw=1;
                cut={8'hfe,32'h329e9368,16'h0201,96'h00100000_0f563412_01000040,16'hbc0a,8'hfb};
                for (int i=0;i<22;i+=S) begin
                    injected=cut>>(8*i);
                    injected_k=22'h200001>>i;
                    tick();
                end
                if (tlps!=2 || corrupt || ferrors) $fatal(1,"%m cut-through nullification");
                raw=0; injected_k=0;
            end
        end
        pause_req=1;
        for (int j=0; j<40 && !ends; j++) begin
            #1;
            if (paused && offset+W/8!=16) $fatal(1,"%m early EDS");
            tick();
        end
        if (ends!=1 || ferrors) $fatal(1,"%m EDS");
        pause_req=0; os_boundary=1; step=0; tick(); os_boundary=0; step=1; tick();
        raw=1;
        expected=MEM; expected_seq=12'habc; expected_len=3;
        inject(READ^(160'd1<<84),20);
        inject(ACK^(64'd1<<52),8);
        inject({32'hc0c0c0c0,~32'h59a91fa1,MEM,32'hbc6a005f},24);
        if (tlps!=4 || corrupt!=1 || crc_errors!=1 || ferrors) $fatal(1,"%m integrity");
        inject({32'hc0c0c0c0,READ},24);
        if (corrupt!=2) $fatal(1,"%m nullification accepted without inverted LCRC");
        if (S==64) begin
            inject({32'b0,READ,READ,READ},64);
            inject({64'b0,ACK,64'b0,ACK,64'b0,ACK,64'b0,ACK},64);
            if (tlps!=7 || dllps!=6) $fatal(1,"%m simultaneous endings");
        end
        inject(READ^(160'd1<<21),20);
        if (ferrors!=1) $fatal(1,"%m missed framing CRC");
        clear=1; tick(); clear=0;
        inject(64'h000000000090801f,4);
        if (ferrors!=2) $fatal(1,"%m misplaced EDS");
        clear=1; tick(); clear=0;
        os_boundary=1; step=0; tick(); os_boundary=0; step=1;
        if (ferrors!=3) $fatal(1,"%m ordered set without EDS");
        clear=1; tick(); clear=0;
        pause_req=1; raw=0;
        repeat(16/(W/8)) tick();
        if (ends!=2 || ferrors!=3) $fatal(1,"%m valid last-DW EDS");
        pause_req=0; raw=1; injected=0; tick();
        if (ferrors!=4 || framing_lane!=={N{1'b1}}) $fatal(1,"%m missing ordered set");
        if (N>=2) begin
            clear=1; tick(); clear=0;
            injected=16'h0f00; tick();
            if (ferrors!=5 || framing_lane!==N'(2)) $fatal(1,"%m Lane 1 after IDL");
        end
        done=1;
    end
endmodule

module tb_frame;
    bit clk;
    always #5 clk=!clk;
    wire [4:0] done;
    frame_scenario #(1,8) a(clk,done[0]);
    frame_scenario #(2,8) b(clk,done[1]);
    frame_scenario #(4,16) c(clk,done[2]);
    frame_scenario #(8,32) d(clk,done[3]);
    frame_scenario #(16,32) e(clk,done[4]);
    initial begin
        wait (&done);
        $display("PASS framing: legacy, block mode, packed TLP/DLLP, PAD, EDS, nullification and errors");
        $finish;
    end
    initial #40000 $fatal(1,"frame timeout");
endmodule
