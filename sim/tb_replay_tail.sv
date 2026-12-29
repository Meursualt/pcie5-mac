// The last eight bytes of a replay share a PIPE beat with a fresh Cpl,
// unless a second Nak has requested another pass over the same TLP.
module tb_replay_tail #(parameter int N=8);
    import pcie_pkg::*;
    import pcie_dl_pkg::*;
    bit clk, rst_n, send;
    always #5 clk=!clk;
    bit [1183:0] cpl;
    bit [10:0] len;
    bit [32*N-1:0] response;
    bit [4*N-1:0] keys;
    wire [32*N-1:0] data;
    wire [4*N-1:0] k;
    wire [2:0] ready;
    wire active, outstanding, timeout, recovery, protocol_error, bad_dllp, fc_error;
    pcie_dl #(.LANES(N)) dut(
        .clk,.rst_n,.link_up(rst_n),.in_l0(rst_n),.tx_hold(1'b0),.capture_data(rst_n),
        .gen(3'd1),.link_width(5'(N)),.pclk_rate(5'd0),.symbol_step(rst_n),.tx_take(rst_n),
        .pause_req(1'b0),.block_offset(4'd0),.tx_data(data),.tx_k(k),
        .rx_valid(rst_n),.block_start(1'b0),.os_boundary(1'b0),.rx_error(1'b0),
        .rx_data(active ? response : data),.rx_k(active ? keys : k),
        .link_disable(1'b0),.feature_enable(1'b0),.extended_sync(1'b0),.mps(3'd0),
        .dl_active(active),.tx_valid({send,2'b0}),.tx_tlp({cpl,2368'b0}),
        .tx_dwords({len,22'b0}),.tx_ready(ready),.rx_ready(3'd7),.posted_cfg(1'b0),
        .aspm_reject(1'b0),.pm_valid(1'b0),.block_tlp(1'b0),.ack_only(1'b0),.pm_type(8'b0),
        .recovery_req(recovery),.outstanding,.bad_dllp,.replay_timeout(timeout),
        .protocol_error,.fc_error);

    task automatic reply(input bit nak, input logic [11:0] id);
        logic [31:0] p;
        p=ack_packet(nak,id);
        response[63:0]={END_K,dllp_crc(p),p,SDP}; keys[7:0]=8'h81;
        for (int i=8;i<N;i++) begin response[i*8+:8]=PAD; keys[i]=1; end
        @(negedge clk); response=0; keys=0;
    endtask
    always @(posedge clk) if (rst_n && (timeout || recovery || protocol_error || bad_dllp || fc_error))
        $fatal(1,"unexpected DL error");
    task automatic exercise(input bit again, input logic [11:0] id);
        len=2*N; send=1;
        cpl[95:0]=pcie_tlp_pkg::completion_header(0,16'h100,0,len-3,4*(len-3),0);
        do @(posedge clk); while (!ready[2]);
        @(negedge clk); send=0;
        repeat(3) @(negedge clk);
        reply(1,id-1'b1);
        for (int pass=0;pass<=again;pass++) begin
            do @(posedge clk); while (!(k[0] && data[7:0]==STP));
            if ({data[11:8],data[23:16]}!==id || ready[2]) $fatal(1,"wrong replay");
            @(negedge clk);
            len=3; cpl[95:0]=pcie_tlp_pkg::completion_header(0,16'h100,0,0,4,0);
            send=1;
            if (again && !pass) reply(1,id-1'b1);
            else @(negedge clk);
            @(posedge clk);
            if (!k[7] || data[63:56]!==END_K) $fatal(1,"truncated replay");
            if (again && !pass) begin
                if (ready[2] || (k[8] && data[71:64]==STP)) $fatal(1,"fresh Cpl passed Nak");
            end else if (!ready[2] || !k[8] || data[71:64]!==STP ||
                         {data[75:72],data[87:80]}!==id+12'd1 || !k[27] || data[223:216]!==END_K)
                $fatal(1,"x%0d replay tail lost fresh Cpl",N);
        end
        @(negedge clk); send=0;
        reply(0,id+12'd1);
        @(negedge clk);
        if (outstanding) $fatal(1,"Ack did not retire pair");
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        wait(active); @(negedge clk);
        exercise(0,0); exercise(1,2);
        $display("PASS x%0d replay tail packs new Cpl unless Nak arrives",N);
        $finish;
    end
    initial #4000 $fatal(1,"stalled replay");
endmodule
