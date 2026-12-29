// Gen3..5 x1. Two Retimers leave 4 or 20 SKP symbols. Original PIPE
// then removes or inserts four more before the four-symbol tail.
module tb_skp_blocks #(parameter int W=32, G=3, DIV=1);
    timeunit 1ps;
    timeprecision 1ps;
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    localparam int B=W/8, WORDS=16/B, N=G==3 ? 1 : 4;
    localparam bit [31:0] ACK0=ack_packet(0,0), ACK1=ack_packet(0,1);
    // Gen3 tests the first Data Block after SDS. Three extra Idle
    // blocks give Gen4/5 odd accumulated parity before the SKP.
    localparam bit [128*(N+1)-1:0] DATA={
        32'b0,dllp_crc(ACK1),ACK1,SDP_TOKEN,32'b0,
        EDS_TOKEN,dllp_crc(ACK0),ACK0,SDP_TOKEN,32'b0,{(128*(N-1)){1'b0}}};
    bit clk, rst_n, rx_valid, step, first, control;
    always #(((500*B)>>(G-3))/DIV) clk=!clk;
    bit [1:0] header;
    bit [W-1:0] pins;
    bit [2:0] status, expect_fault;
    wire os_valid, margin_valid, stream_valid, block_start, os_boundary;
    wire rx_error, lane_error, parity_error, first_parity_error, second_parity_error;
    wire [3:0] os_kind, os_tail;
    wire [14:0] margin;
    wire [W-1:0] data;
    wire [B-1:0] keys;
    pcie_phy_rx #(.LANES(1),.PIPE_WIDTH(W)) rx(
        .clk,.rst_n,.state(pcie_pkg::L0),.gen(3'(G)),.disable_scramble(1'b0),.precode(G==5),
        .check_pattern(1'b0),.seed_index(3'b0),.rx_valid,.rx_data_valid(step),
        .rx_start_block(first),.rx_header(header),.rx_status(status),.rx_data(pins),.rx_k(B'(0)),
        .active(1'b1),.link_width(5'd1),.lane_base(4'b0),.reversed(1'b0),.clear_runs(1'b0),
        .capture_data(rx_valid),.framing_error(1'b0),.lane_error,.rx_error,.os_valid,.os_kind,.os_tail,
        .margin_valid,.margin,.parity_error,.first_parity_error,.second_parity_error,
        .stream_valid,.stream_data(data),.stream_k(keys),.block_start,.os_boundary);

    int events, beats, markers, accepted;
    always @(posedge clk) if (rx_valid) begin
        if ({rx_error,lane_error}!==0) $fatal(1,"RX fault status=%b pins=%h",status,pins);
        if ({parity_error,first_parity_error,second_parity_error}!==expect_fault)
            $fatal(1,"parity %b expected %b",{parity_error,first_parity_error,second_parity_error},expect_fault);
        if (margin_valid!==(os_valid && os_kind==OS_CTL) || (margin_valid && margin!=={8'h9c,7'h38}))
            $fatal(1,"margin valid=%b fields=%h",margin_valid,margin);
        if (os_valid) begin
            if (events>=2 || os_tail!==OS_DATA || os_kind!==(events==0 ? OS_SDS : control ? OS_CTL : OS_SKP))
                $fatal(1,"event %0d kind %h",events,os_kind);
            events++;
        end
        if (os_boundary) begin
            if (beats!=N*WORDS || stream_valid) $fatal(1,"boundary at beat %0d",beats);
            markers++;
        end
        if (stream_valid) begin
            if (beats>=(N+1)*WORDS || {keys,data}!=={B'(0),DATA[beats*W+:W]} ||
                block_start!==(beats%WORDS==0)) $fatal(1,"data beat %0d got %h",beats,data);
            beats++;
        end
    end

    task automatic send(input bit [W-1:0] value, input bit [1:0] hdr,
                        input bit [2:0] report=0, faults=0, input bit between=0);
        if (accepted==64) begin
            step=0; first=0; status=0; expect_fault=0;
            @(negedge clk); accepted=0;
        end
        step=1; first=hdr!=0; header=hdr; pins=value; status=report; expect_fault=faults;
        accepted++;
        @(negedge clk);
        for (int i=1;i<DIV;i++) begin
            step=0; first=0; status=3'(between && i==DIV-1); expect_fault=0;
            @(negedge clk);
        end
    endtask

    bit [22:0] q;
    bit parity;
    task automatic send128(input bit [127:0] plain, input bit payload);
        bit prev, scrambled;
        bit [127:0] encoded;
        // SDS advances the LFSR without applying its mask. Check
        // parity before the optional per-block Gen5 precoder.
        prev=1;
        for (int j=0;j<128;j++) begin
            scrambled=plain[j]^q[22];
            q={q[21:0],1'b0} ^ (q[22] ? 23'h210125 : 23'b0);
            if (payload) parity^=scrambled;
            encoded[j]=payload ? scrambled^(G==5 && prev) : plain[j];
            prev=encoded[j];
        end
        for (int i=0;i<WORDS;i++) send(encoded[i*W+:W],i==0 ? (payload ? HDR_DATA : HDR_OS) : 0);
    endtask

    task automatic trial(input int prefix, report_at, input bit ctl, input bit [2:0] flip=0);
        bit [31:0] tail;
        bit check_now, final_word;
        rst_n=0; rx_valid=0; step=0; first=0; status=0;
        repeat(2) @(negedge clk);
        rst_n=1; @(negedge clk); // loss of lock loads the Lane 0 seed
        events=0; beats=0; markers=0; accepted=0;
        q=23'h1dbfbc; parity=0; control=ctl; rx_valid=1;
        send128(sds_pattern(3'(G)),0);
        for (int i=0;i<N;i++) send128(DATA[i*128+:128],1);
        check_now=G==3 || ctl;
        // No Command, payload 9Ch, CRC 19h. Parity errors are
        // independent of the margin command and its CRC.
        tail=ctl ? {16'h9c38,{3{parity}},5'h19,SKP_CTL} :
                   {q[7:0],q[15:8],parity,q[22:16],SKP_END};
        tail[15:13]^=flip;
        for (int j=0;j<prefix+4;j+=B) begin
            final_word=j+B==prefix+4;
            send(j<prefix ? {B{skp_id(3'(G))}} : tail[(j%4)*8+:W],j==0 ? HDR_OS : 0,
                 j==report_at ? (prefix==0 ? 3'b010 : 3'b001) : 0,
                 final_word && check_now ? flip : 0, report_at<0 && j+B==prefix);
            if (final_word && check_now) parity=0;
            if (rx.lane[0].codec.lfsr!==q || rx.lane[0].codec.parity!==parity)
                $fatal(1,"SKP prefix=%0d report=%0d byte=%0d LFSR or parity",prefix,report_at,j);
        end
        send128(DATA[128*N+:128],1);
        step=0; first=0; repeat(3) @(negedge clk);
        if (events!=2 || markers!=1 || beats!=(N+1)*WORDS)
            $fatal(1,"events=%0d markers=%0d beats=%0d",events,markers,beats);
    endtask
    initial begin
        for (int ctl=0;ctl<=(G>=4);ctl++) for (int prefix=0;prefix<=24;prefix+=24) begin
            for (int j=0;j<=prefix;j+=B) trial(prefix,j,ctl[0]);
            // At a faster PCLK, place the only 001 in the gap just
            // before SKP_END. The gap carries no prefix data.
            if (DIV>1 && prefix) trial(prefix,-1,ctl[0]);
            trial(prefix,prefix,ctl[0],3'b100);
            if (ctl) begin
                trial(prefix,0,1,3'b010);
                trial(prefix,prefix,1,3'b001);
            end
        end
        $display("PASS Gen%0d x1 W%0d DIV=%0d zero/24 SKP prefixes, EDS, margin and parity",G,W,DIV);
        $finish;
    end
endmodule
