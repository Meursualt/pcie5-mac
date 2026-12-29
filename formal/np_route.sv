// Base 5.0 sections 7.5.1.1.3 and 7.5.1.3. Compare full byte
// addresses at each NP queue input with the RP's live register image.
module proof_np_route;
    localparam int MPS=128, T=8*(MPS+20);
    pcie_controller #(.ROOT_PORT(1),.LANES(16),.PIPE_WIDTH(32),.MAX_PAYLOAD(MPS)) dut();
    wire [2:0] cmd=dut.tl.registers.command[2:0];
    wire master=cmd[2] && !dut.tl.registers.d3hot;
    wire [31:0] mem=dut.tl.registers.mem_window, pref=dut.tl.registers.pref_window;
    wire [63:0] mem_lo={32'd0,mem[15:4],20'd0}, mem_hi={32'd0,mem[31:20],20'hfffff};
    wire [63:0] pref_lo={dut.tl.registers.pref_upper_base,pref[15:4],20'd0};
    wire [63:0] pref_hi={dut.tl.registers.pref_upper_limit,pref[31:20],20'hfffff};
    wire [31:0] io_lo={dut.tl.registers.io_base[31:12],12'd0};
    wire [31:0] io_hi={dut.tl.registers.io_limit[31:12],12'hfff};
    for (genvar i=0;i<4;i++) begin : packet
        wire [127:0] h=dut.dl.store.packets[T*i+:128];
        wire [31:0] first={h[71:64],h[79:72],h[87:80],h[95:90],2'b0};
        wire [31:0] last={h[103:96],h[111:104],h[119:112],h[127:122],2'b0};
        wire [63:0] address=h[5] ? {h[71:64],h[79:72],h[87:80],h[95:88],last} : {32'd0,first};
        wire io_alias=dut.tl.registers.isa_enable && first<'h10000 && first[9:0]>=256;
        wire io_hit=cmd[0] && !io_alias && first>=io_lo && first<=io_hi;
        wire mem_hit=cmd[1] && ((address>=mem_lo && address<=mem_hi) ||
                                 (address>=pref_lo && address<=pref_hi));
        always_comb case (h[7:0])
            8'h00,8'h20: assert(dut.dl.store.np_route[i]==(master && !mem_hit));
            8'h02,8'h42: assert(dut.dl.store.np_route[i]==(master && !io_hit));
            default: ;
        endcase
    end
endmodule
