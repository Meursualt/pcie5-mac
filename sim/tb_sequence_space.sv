// Exercise each sequence value on the complete framing path. Check both
// transmitted CRCs against serial division as well as the decoded packets.
module tb_sequence_space;
    import pcie_dl_pkg::*;
    import pcie_tlp_pkg::*;
    localparam int T=1184;
    bit clk, rst_n, legacy, valid, control, clear;
    bit [3:0] offset;
    logic [T-1:0] packet, expected;
    logic [10:0] words;
    logic [11:0] number;
    logic [31:0] crc, message;
    wire [31:0] lcrc;
    wire [511:0] data;
    wire [63:0] data_k;
    wire [3:0] tv, bad;
    wire [7:0] dv;
    wire [4*T-1:0] tlp;
    wire [47:0] seq;
    wire [43:0] dwords;
    wire [255:0] dllp;
    wire bad_dllp, framing_error, ready, sent;
    int packets, controls;

    pcie_lcrc tx_crc(.packet,.dwords(words),.seq(number),.lcrc);
    pcie_tx_framer #(.LANES(16)) tx(
        .clk,.rst_n,.link_up(rst_n),.legacy,.link_width(5'd16),.valid,.is_dllp(control),
        .packet,.dllp(packet[31:0]),.dwords(words),.seq(number),.lcrc,.ready,.sent_tlp(sent),.step(1'b1),
        .pause_req(1'b0),.block_offset(offset),.data,.data_k);
    pcie_rx_framer #(.LANES(16)) rx(
        .clk,.rst_n,.clear,.legacy,.link_width(5'd16),.valid(rst_n),
        .block_start(offset==0),.os_boundary(1'b0),.data,.data_k,
        .tlp_valid(tv),.bad_tlp(bad),.tlp,.dwords,.seq,.dllp_valid(dv),.dllp,.bad_dllp,.framing_error);

    task automatic transfer;
        clk=1; #1;
        if (|bad || bad_dllp || framing_error) $fatal(1,"frame integrity %d",number);
        if (|tv) begin
            if (tv!==1 || seq[11:0]!==number || dwords[10:0]!==words || tlp[T-1:0]!==expected)
                $fatal(1,"TLP %d",number);
            packets++;
        end
        if (|dv) begin
            if (dv!==1 || dllp[31:0]!==message) $fatal(1,"DLLP %d",number);
            controls++;
        end
        clk=0; offset+=4; #1;
    endtask

    initial begin
        transfer(); rst_n=1;
        for (int mode=0;mode<2;mode++) begin
            legacy=mode; valid=0; clear=1; offset=0; #1; transfer(); clear=0;
            for (int n=0;n<4096;n++) begin
                number=n;
                words=3+n%33;
                packet='1;
                packet[95:0]=request_header(words==3 ? MRD : MWR,64'h4000,0,16'h410,0,
                                             8'(n),words==3 ? 1 : words-3,15,words>4 ? 15 : 0);
                for (int i=3;i<words;i++) packet[32*i+:32]={number,8'(i),~number};
                expected=packet & ({T{1'b1}}>>(T-words*32));
                crc=seq_crc(number);
                for (int i=0;i<words*4;i++) crc=crc_byte(crc,packet[8*i+:8]);
                control=0; valid=1; #1;
                if (!ready || lcrc!==~crc) $fatal(1,"transmitter LCRC %d",number);
                while (!sent) begin
                    transfer(); valid=0; #1;
                end
                transfer();
                control=1; valid=1; message=ack_packet(n[0],number);
                packet[31:0]=message; #1;
                if (!ready || data[(legacy ? 40 : 48)+:16]!==dllp_crc(message))
                    $fatal(1,"transmitter DLLP %d",number);
                transfer();
                if (packets!=controls || controls!=4096*mode+n+1)
                    $fatal(1,"missing packet %d",number);
            end
        end
        $display("PASS complete sequence space: %0d TLPs, %0d DLLPs, legacy and block framing",packets,controls);
        $finish;
    end
endmodule
